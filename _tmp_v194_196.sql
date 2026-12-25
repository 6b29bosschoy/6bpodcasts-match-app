-- v194: Phase B2 女仔優先＋男仔排隊（老闆 2026-12-25 拍板：每位女仔每日最多被派入 2 個男仔盒）
-- 1) 新表 round_box_exposures：記錄邊個男仔盒已獲派邊位女仔（按香港日期計）
-- 2) get_round_center：男仔開盒／補格時跳過今日已曝光 2 次嘅女仔；女仔盒唔受上限（女仔優先一定有盒開）
-- 3) 回傳 queue_waiting（男仔有候選人但因上限未派滿 → 前台顯示「男仔排隊中」）

create table if not exists public.round_box_exposures (
  round_key text not null references public.rounds(round_key) on delete cascade,
  owner_profile_id uuid not null references public.profiles(id) on delete cascade,
  candidate_id uuid not null references public.profiles(id) on delete cascade,
  day_date date not null,
  created_at timestamptz not null default now(),
  primary key (round_key, owner_profile_id, candidate_id)
);
create index if not exists round_box_exposures_candidate_day_idx
  on public.round_box_exposures (round_key, candidate_id, day_date);
alter table public.round_box_exposures enable row level security;
revoke all on table public.round_box_exposures from public, anon, authenticated;

drop function if exists public.get_round_center(boolean, text);
create or replace function public.get_round_center(p_open boolean default false, p_round_key text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_round public.rounds%rowtype;
  me public.profiles%rowtype;
  v_optin timestamptz;
  ranked jsonb;
  eligible uuid[];
  v_slots uuid[];
  v_new uuid[];
  v_max_slots integer := 3;
  v_idx integer := 1;
  v_streak boolean := false;
  box jsonb := '[]'::jsonb;
  waiting jsonb := '[]'::jsonb;
  mutual jsonb := '[]'::jsonb;
  inbox jsonb := '[]'::jsonb;
  opened boolean := false;
  v_now timestamptz := now();
  v_preheat_bonus boolean := false;
  v_preheat_days integer := 0;
  v_auto boolean := false;
  v_prefs timestamptz;
  v_member_type text;
  v_today date;
  v_open_list uuid[];
  v_queue_waiting boolean := false;
  v_daily_cap integer := 2;
begin
  select * into v_round from public.rounds r
  where (p_round_key is not null and r.round_key = p_round_key)
     or (p_round_key is null and r.is_active)
  order by r.is_active desc, r.starts_at desc
  limit 1;
  if v_round.round_key is null then
    raise exception 'round_unavailable' using errcode = '42501';
  end if;

  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null
  for no key update;
  if me.id is null then
    raise exception 'profile_required' using errcode = '42501';
  end if;
  if (left(v_round.round_key, 3) = 'qa_') <> coalesce(me.is_test, false) then
    raise exception 'profile_required' using errcode = '42501';
  end if;

  -- v192：舊人自動入池（恒常累積池：舊用戶自動參加今屆，沿用上次設定；唔使一㩒確認）
  perform public._auto_enroll_round(v_round.round_key);
  v_today := (v_now at time zone 'Asia/Hong_Kong')::date;

  -- v192：活躍追蹤（每次開 app 最多 15 分鐘寫一次）
  if me.last_seen_at is null or me.last_seen_at < v_now - interval '15 minutes' then
    update public.profiles set last_seen_at = v_now where id = me.id;
    me.last_seen_at := v_now;
  end if;

  select o.opted_in_at, coalesce(o.auto_enrolled, false), o.prefs_updated_at
    into v_optin, v_auto, v_prefs
  from public.round_optins o
  where o.round_key = v_round.round_key and o.profile_id = me.id;
  v_member_type := case when me.created_at < v_round.starts_at then 'old' else 'new' end;

  -- 連續參加 +1 格：上屆（聖誕屆）有開盒，或曾經喺其他屆開過盒
  v_streak := (exists (select 1 from public.christmas_boxes cb where cb.profile_id = me.id)
               or exists (select 1 from public.round_boxes rb
                          where rb.profile_id = me.id and rb.round_key <> v_round.round_key));

  v_preheat_days := (select count(*)::integer from public.round_preheat_opens o
                     where o.round_key = v_round.round_key and o.profile_id = me.id);
  v_preheat_bonus := exists (
    select 1 from public.round_preheat_opens a
    where a.round_key = v_round.round_key and a.profile_id = me.id
      and exists (select 1 from public.round_preheat_opens b where b.round_key = a.round_key and b.profile_id = a.profile_id and b.day_date = a.day_date + 1)
      and exists (select 1 from public.round_preheat_opens c where c.round_key = a.round_key and c.profile_id = a.profile_id and c.day_date = a.day_date + 2)
  );

  v_max_slots := least(8,
    3
    + (case when coalesce(me.bonus_slot_claimed, false) then 1 else 0 end)
    + (case when coalesce(me.share_bonus_unlocked, false) then 2 else 0 end)
    + (case when v_streak then 1 else 0 end)
    + (case when v_preheat_bonus then 1 else 0 end)
    + greatest(0, coalesce(v_round.holiday_bonus_slots, 0))
  );

  -- 未入局：只回傳屆別資料同自己狀態，唔會計算或回傳任何候選人
  if v_optin is null then
    return jsonb_build_object(
      'round', to_jsonb(v_round) - 'is_active',
      'server_now', v_now,
      'opted_in', false,
      'auto_enrolled', v_auto,
      'prefs_updated_at', v_prefs,
      'member_type', v_member_type,
      'last_seen_at', me.last_seen_at,
      'opened', false,
      'box', box,
      'waiting', '[]'::jsonb,
      'mutual', '[]'::jsonb,
      'inbox', '[]'::jsonb,
      'inbox_count', 0,
      'candidate_count', 0,
      'eligible_count', 0,
      'max_slots', v_max_slots,
      'streak_bonus', v_streak,
      'preheat_bonus', v_preheat_bonus,
      'preheat_days', v_preheat_days,
      'holiday_bonus_slots', greatest(0, coalesce(v_round.holiday_bonus_slots, 0)),
      'bonus_slot_claimed', coalesce(me.bonus_slot_claimed, false),
      'share_bonus_unlocked', coalesce(me.share_bonus_unlocked, false),
      'paused', me.matching_paused,
      'hidden', me.is_hidden,
      'female_priority', true,
      'daily_female_exposure_cap', v_daily_cap,
      'queue_waiting', false
    );
  end if;

  select coalesce(jsonb_agg(to_jsonb(r) order by r.position), '[]'::jsonb)
  into ranked
  from public.round_ranked_candidates(v_round.round_key) with ordinality r(
    profile_id, threads_handle, nickname, gender, age_band, self_height, district, smoking, drinking,
    interests, shared_interests, match_score, interest_sent, personality_self, personality_score,
    personality_badge, personality_reasons, mutual, my_open, their_open, handle_platform, recent_active, prior_history, position
  );

  -- 可配對候選人：未互選、未發過興趣、未略過；有人主動傳紙仔／想認識優先
  select array(
    select (r->>'profile_id')::uuid
    from jsonb_array_elements(ranked) r
    where r->>'threads_handle' is null
      and not (r->>'interest_sent')::boolean
      and not exists (
        select 1 from public.round_skips s
        where s.round_key = v_round.round_key and s.profile_id = me.id
          and s.candidate_id = (r->>'profile_id')::uuid
      )
    order by
      (r->>'recent_active')::boolean desc,
      (r->>'prior_history')::boolean asc,
      (case when exists (
        select 1 from public.match_interests mi
        where mi.from_profile = (r->>'profile_id')::uuid and mi.to_profile = me.id
      ) or exists (
        select 1 from public.blind_box_notes bn
        where bn.sender_profile = (r->>'profile_id')::uuid and bn.recipient_profile = me.id
      ) then 1 else 0 end) desc,
      (r->>'match_score')::integer desc,
      jsonb_array_length(r->'shared_interests') desc,
      (r->>'profile_id')::uuid
  ) into eligible;

  -- B2 女仔優先（老闆 2026-12-25 拍板：每位女仔每日最多被派入 2 個男仔盒）
  -- 男仔盒揀候選時，跳過今日已達到 2 個男仔盒上限嘅女仔；女仔盒唔受上限（女仔優先保證有盒開）
  select coalesce(array_agg(e order by ord), '{}'::uuid[]) into v_open_list
  from unnest(eligible) with ordinality as u(e, ord)
  where me.gender <> '男仔'
     or (select count(distinct x.owner_profile_id)
         from public.round_box_exposures x
         where x.round_key = v_round.round_key
           and x.candidate_id = e
           and x.day_date = v_today
           and x.owner_profile_id <> me.id) < v_daily_cap;

  if v_now >= v_round.reveals_at then
    if p_open and not me.matching_paused and not me.is_hidden then
      v_slots := '{}'::uuid[];
      for v_idx in 1..coalesce(cardinality(v_open_list), 0) loop
        exit when cardinality(v_slots) >= v_max_slots;
        v_slots := array_append(v_slots, v_open_list[v_idx]);
      end loop;
      insert into public.round_boxes (round_key, profile_id, opened_at, slots)
      values (v_round.round_key, me.id, v_now, v_slots)
      on conflict (round_key, profile_id) do nothing;
    end if;

    select b.slots into v_slots
    from public.round_boxes b
    where b.round_key = v_round.round_key and b.profile_id = me.id;
    opened := found;

    if opened then
      -- 保留原 slots，只補空位（例如之後領取 BONUS／分享加碼令 max_slots 增加）
      select coalesce(array_agg(e order by ord), '{}'::uuid[]) into v_new
      from unnest(v_slots) with ordinality as u(e, ord)
      where e is not null;

      if cardinality(v_new) < v_max_slots and not me.matching_paused and not me.is_hidden then
        for v_idx in 1..coalesce(cardinality(v_open_list), 0) loop
          exit when cardinality(v_new) >= v_max_slots;
          if not (v_open_list[v_idx] = any(v_new)) then
            v_new := array_append(v_new, v_open_list[v_idx]);
          end if;
        end loop;
      end if;

      if v_new is distinct from v_slots then
        update public.round_boxes
        set slots = v_new
        where round_key = v_round.round_key and profile_id = me.id;
        v_slots := v_new;
      end if;

      -- 記錄男仔盒曝光（用嚟計每日每位女仔最多被派入 2 個男仔盒）
      if me.gender = '男仔' and cardinality(v_slots) > 0 then
        insert into public.round_box_exposures (round_key, owner_profile_id, candidate_id, day_date, created_at)
        select v_round.round_key, me.id, s, v_today, v_now
        from unnest(v_slots) s
        join public.profiles cp on cp.id = s and cp.gender = '女仔'
        on conflict (round_key, owner_profile_id, candidate_id) do nothing;
      end if;

      -- 男仔排隊狀態：有候選人但因為女仔每日曝光上限而未派滿
      v_queue_waiting := (me.gender = '男仔') and (cardinality(v_new) < least(v_max_slots, cardinality(eligible)));

      select coalesce(jsonb_agg((r - 'position' - 'self_height' - 'smoking' - 'drinking' - 'recent_active' - 'prior_history') || jsonb_build_object('slot', slot) order by slot), '[]'::jsonb)
      into box
      from unnest(v_slots) with ordinality b(candidate, slot)
      join jsonb_array_elements(ranked) r on r->>'profile_id' = b.candidate::text
      where r->>'threads_handle' is null
        and not exists (
          select 1 from public.round_skips s
          where s.round_key = v_round.round_key and s.profile_id = me.id and s.candidate_id = b.candidate
        );
    end if;
  end if;

  -- 揭曉前（12/31 20:00 前）絕唔回傳任何身份資料：waiting / mutual / inbox 一律留空
  -- （只會回傳上面嘅 eligible_count 真實人數）
  if v_now >= v_round.reveals_at then
    select coalesce(jsonb_agg(r - 'position' - 'self_height' - 'smoking' - 'drinking' - 'recent_active' - 'prior_history'), '[]'::jsonb) into waiting
    from jsonb_array_elements(ranked) r
    where r->>'threads_handle' is null and (r->>'interest_sent')::boolean
      and not exists (
        select 1 from public.round_skips s
        where s.round_key = v_round.round_key and s.profile_id = me.id
          and s.candidate_id = (r->>'profile_id')::uuid
      );

    select coalesce(jsonb_agg(r - 'position' - 'self_height' - 'smoking' - 'drinking' - 'recent_active' - 'prior_history'), '[]'::jsonb) into mutual
    from jsonb_array_elements(ranked) r
    where r->>'threads_handle' is not null;

    with incoming_threads as (
      select distinct on (n.sender_profile)
        n.sender_profile as other_id,
        n.body as latest_note,
        n.created_at as latest_at
      from public.blind_box_notes n
      where n.recipient_profile = me.id
        and n.created_at >= v_round.starts_at
      order by n.sender_profile, n.created_at desc, n.id desc
    )
    select coalesce(jsonb_agg(z.item order by it.latest_at desc), '[]'::jsonb)
    into inbox
    from incoming_threads it
    left join jsonb_array_elements(ranked) r on r->>'profile_id' = it.other_id::text
    cross join lateral (
      select case when r is not null then (r - 'position' - 'self_height' - 'smoking' - 'drinking' - 'recent_active' - 'prior_history')
        else jsonb_build_object(
          'profile_id', it.other_id, 'threads_handle', null,
          'nickname', '秘密對象 ' || upper(substr(md5(v_round.round_key || least(me.id::text, it.other_id::text) || greatest(me.id::text, it.other_id::text)), 1, 4)),
          'gender', null, 'age_band', null, 'self_height', null, 'district', null, 'smoking', null, 'drinking', null,
          'interests', '[]'::jsonb, 'shared_interests', '[]'::jsonb, 'match_score', 0, 'interest_sent', false,
          'personality_self', null, 'personality_score', 0, 'personality_badge', false, 'personality_reasons', '[]'::jsonb,
          'mutual', false, 'my_open', false, 'their_open', false, 'handle_platform', null, 'preheat_only', true
        ) end || jsonb_build_object(
          'latest_note', case when public.contains_contact_info(it.latest_note) then '（訊息含聯絡資料，已隱藏）' else it.latest_note end,
          'latest_note_at', it.latest_at,
          'unread', exists (
            select 1 from public.blind_box_notes n2
            where n2.sender_profile = it.other_id and n2.recipient_profile = me.id
              and n2.created_at > coalesce((select rd.last_read_at from public.round_note_reads rd
                                            where rd.round_key = v_round.round_key and rd.profile_id = me.id and rd.other_profile = it.other_id), 'epoch'::timestamptz)
          )
        ) as item
    ) z;
  else
    -- 開盒前：只回傳每日配對／紙仔往來（匿名「秘密對象 XXXX」，唔露性別／年齡／地區）
    with incoming_threads as (
      select distinct on (n.sender_profile)
        n.sender_profile as other_id,
        n.body as latest_note,
        n.created_at as latest_at
      from public.blind_box_notes n
      where n.recipient_profile = me.id
        and n.created_at >= v_round.starts_at
      order by n.sender_profile, n.created_at desc, n.id desc
    )
    select coalesce(jsonb_agg(jsonb_build_object(
      'profile_id', it.other_id, 'threads_handle', null,
      'nickname', '秘密對象 ' || upper(substr(md5(v_round.round_key || least(me.id::text, it.other_id::text) || greatest(me.id::text, it.other_id::text)), 1, 4)),
      'gender', null, 'age_band', null, 'self_height', null, 'district', null, 'smoking', null, 'drinking', null,
      'interests', '[]'::jsonb, 'shared_interests', '[]'::jsonb, 'match_score', 0, 'interest_sent', false,
      'personality_self', null, 'personality_score', 0, 'personality_badge', false, 'personality_reasons', '[]'::jsonb,
      'mutual', false, 'my_open', false, 'their_open', false, 'handle_platform', null, 'preheat_only', true,
      'latest_note', case when public.contains_contact_info(it.latest_note) then '（訊息含聯絡資料，已隱藏）' else it.latest_note end,
      'latest_note_at', it.latest_at,
      'unread', exists (
        select 1 from public.blind_box_notes n2
        where n2.sender_profile = it.other_id and n2.recipient_profile = me.id
          and n2.created_at > coalesce((select rd.last_read_at from public.round_note_reads rd
                                        where rd.round_key = v_round.round_key and rd.profile_id = me.id and rd.other_profile = it.other_id), 'epoch'::timestamptz)
      )
    ) order by it.latest_at desc), '[]'::jsonb)
    into inbox
    from incoming_threads it;
  end if;

  return jsonb_build_object(
    'round', to_jsonb(v_round) - 'is_active',
    'server_now', v_now,
    'opted_in', true,
    'opted_in_at', v_optin,
    'auto_enrolled', v_auto,
    'prefs_updated_at', v_prefs,
    'member_type', v_member_type,
    'last_seen_at', me.last_seen_at,
    'opened', opened,
    'box', box,
    'waiting', waiting,
    'mutual', mutual,
    'inbox', inbox,
    'inbox_count', (select count(*)::integer from jsonb_array_elements(inbox) e where coalesce((e->>'unread')::boolean, false)),
    'candidate_count', case when opened then (select count(*)::integer from jsonb_array_elements(box) e where not (coalesce((e->>'mutual')::boolean, false) and (e->>'threads_handle') is null)) else least(v_max_slots, cardinality(eligible)) end,
    'eligible_count', cardinality(eligible),
    'max_slots', v_max_slots,
    'streak_bonus', v_streak,
    'preheat_bonus', v_preheat_bonus,
    'preheat_days', v_preheat_days,
    'holiday_bonus_slots', greatest(0, coalesce(v_round.holiday_bonus_slots, 0)),
    'bonus_slot_claimed', coalesce(me.bonus_slot_claimed, false),
    'share_bonus_unlocked', coalesce(me.share_bonus_unlocked, false),
    'paused', me.matching_paused,
    'hidden', me.is_hidden,
    'female_priority', true,
    'daily_female_exposure_cap', v_daily_cap,
    'queue_waiting', v_queue_waiting
  );
end;
$$;
revoke all on function public.get_round_center(boolean, text) from public, anon, authenticated;
grant execute on function public.get_round_center(boolean, text) to authenticated;

notify pgrst, 'reload schema';


-- v195: 簡化版（恆常開放）+ P0 修正
-- 1) join_active_round：取消「截止登記」限制（平台恆常開放，隨時可以登記入局）
-- 2) get_preheat_state / open_preheat_box：正式屆（非 qa_）每日配對唔再受招募期限制，持續到 2027-03-30 23:59:59 HKT（直至新活動）；qa_ 屆沿用模擬日期
-- 3) 預熱盒連續 3 日 +1 格 → 累計拆滿 3 日 +1 格（斷一日唔懲罰、唔清零）
-- 4) get_round_pool_stats：今日新登記／男／女改計真正新登記 profile（created_at 今日 HKT），唔再將舊人自動入池當今日新增
-- 注意：本檔取代 v173 join_active_round、v188 get_preheat_state、v192 open_preheat_box、v194 get_round_center、v185 get_round_pool_stats
create or replace function public.join_active_round(
  p_whatsapp text default null,
  p_email text default null,
  p_offline_priority boolean default false,
  p_dating_goal text default null,
  p_preferred_age text default null,
  p_preferred_height text default null,
  p_district text default null,
  p_round_key text default null
)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_round public.rounds%rowtype;
  me public.profiles%rowtype;
  v_clean_email text;
  v_clean_wa text;
  v_now timestamptz := now();
begin
  select * into v_round from public.rounds r
  where (p_round_key is not null and r.round_key = p_round_key)
     or (p_round_key is null and r.is_active)
  order by r.is_active desc, r.starts_at desc
  limit 1;
  if v_round.round_key is null then
    raise exception 'round_unavailable' using errcode = '42501';
  end if;
  -- v195 恆常開放：唔再分招募期，任何時間都可以登記／入局

  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null
  for update;
  if me.id is null then
    raise exception 'profile_required' using errcode = '42501';
  end if;
  if (left(v_round.round_key, 3) = 'qa_') <> coalesce(me.is_test, false) then
    raise exception 'profile_required' using errcode = '42501';
  end if;

  v_clean_email := nullif(lower(trim(coalesce(p_email, ''))), '');
  if v_clean_email is not null and (v_clean_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or char_length(v_clean_email) > 120) then
    raise exception 'invalid_email' using errcode = '22023';
  end if;

  v_clean_wa := nullif(regexp_replace(trim(coalesce(p_whatsapp, '')), '[^0-9+]', '', 'g'), '');
  if v_clean_wa is not null and length(regexp_replace(v_clean_wa, '[^0-9]', '', 'g')) < 8 then
    raise exception 'invalid_whatsapp' using errcode = '22023';
  end if;

  if p_dating_goal is not null and p_dating_goal not in ('認真拍拖', '由朋友開始', '隨緣') then
    raise exception 'invalid_profile' using errcode = '22023';
  end if;
  if p_preferred_age is not null and p_preferred_age not in ('18–24', '25–29', '30–35', '36–40', '41–45', '46–50', '50+', '51+', '唔介意年齡') then
    raise exception 'invalid_profile' using errcode = '22023';
  end if;
  if p_district is not null and p_district not in ('港島', '九龍', '新界') then
    raise exception 'invalid_profile' using errcode = '22023';
  end if;

  insert into public.round_optins (round_key, profile_id, opted_in_at)
  values (v_round.round_key, me.id, v_now)
  on conflict (round_key, profile_id) do nothing;

  update public.profiles set
    notify_email = coalesce(v_clean_email, notify_email),
    notify_whatsapp = coalesce(v_clean_wa, notify_whatsapp),
    dating_goal = coalesce(p_dating_goal, dating_goal),
    preferred_age = coalesce(p_preferred_age, preferred_age),
    preferred_height = coalesce(nullif(trim(coalesce(p_preferred_height, '')), ''), preferred_height),
    district = coalesce(p_district, district),
    offline_2027_priority = coalesce(p_offline_priority, false) or offline_2027_priority,
    event_waitlist = case when coalesce(p_offline_priority, false) then true else event_waitlist end,
    event_contact = case
      when coalesce(p_offline_priority, false) and coalesce(event_contact, '') = ''
      then coalesce(v_clean_wa, v_clean_email, event_contact)
      else event_contact end,
    waitlist_consented_at = case
      when coalesce(p_offline_priority, false) and waitlist_consented_at is null then v_now
      else waitlist_consented_at end,
    updated_at = now()
  where id = me.id;

  return jsonb_build_object(
    'ok', true,
    'round_key', v_round.round_key,
    'opted_in', true,
    'has_email', (v_clean_email is not null or me.notify_email is not null),
    'has_whatsapp', (v_clean_wa is not null or me.notify_whatsapp is not null),
    'offline_2027_priority', (coalesce(p_offline_priority, false) or me.offline_2027_priority)
  );
end;
$$;
create or replace function public.get_preheat_state(p_round_key text default null)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_round public.rounds%rowtype;
  me public.profiles%rowtype;
  v_now timestamptz := now();
  v_day date := (now() at time zone 'Asia/Hong_Kong')::date;
  v_seq integer;
  v_row public.round_preheat_opens%rowtype;
  v_total integer := 0;
  v_streak integer := 0;
  v_bonus boolean := false;
  v_d date;
  v_prev date := null;
begin
  select * into v_round from public.rounds r
  where (p_round_key is not null and r.round_key = p_round_key) or (p_round_key is null and r.is_active)
  order by r.is_active desc, r.starts_at desc limit 1;
  if v_round.round_key is null then return jsonb_build_object('active', false); end if;
  -- v195 恆常開放：正式屆（非 qa_）每日配對唔再受招募期限制，持續到 2027-03-30 23:59:59 HKT（直至新活動）；qa_ 屆沿用模擬日期
  if left(v_round.round_key, 3) = 'qa_' then
    if v_now < v_round.starts_at or v_now >= v_round.mutual_closes_at then return jsonb_build_object('active', false); end if;
  else
    if v_now >= timestamptz '2027-03-30 15:59:59+00' then return jsonb_build_object('active', false); end if;
  end if;
  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null limit 1;
  if me.id is null then return jsonb_build_object('active', false); end if;

  v_seq := 1 + floor(extract(epoch from (v_now - v_round.starts_at)) / 86400)::integer;
  select * into v_row from public.round_preheat_opens o
    where o.round_key = v_round.round_key and o.profile_id = me.id and o.day_date = v_day;
  select count(*) into v_total from public.round_preheat_opens o
    where o.round_key = v_round.round_key and o.profile_id = me.id;

  -- 連續日數：由今日（如果今日已拆）或尋日倒數
  for v_d in
    select o.day_date from public.round_preheat_opens o
    where o.round_key = v_round.round_key and o.profile_id = me.id order by o.day_date desc
  loop
    if v_prev is null then
      if v_d = v_day or v_d = v_day - 1 then v_streak := 1; v_prev := v_d; else exit; end if;
    else
      if v_d = v_prev - 1 then v_streak := v_streak + 1; v_prev := v_d; else exit; end if;
    end if;
  end loop;

  -- v195：改為累計參與（斷一日唔懲罰、唔清零）— 今屆累計拆滿 3 日即解鎖
  v_bonus := v_total >= 3;

  return jsonb_build_object(
    'active', true,
    'round_key', v_round.round_key,
    'day', v_day,
    'seq', v_seq,
    'opened', v_row.day_date is not null,
    'result', case when v_row.day_date is not null then jsonb_build_object(
      'score', v_row.score,
      'personality_self', v_row.personality_self,
      'answer_label', v_row.answer_label,
      'answer_prompt', v_row.answer_prompt,
      'day', v_row.day_date,
      'profile_id', v_row.match_profile_id,
      'code', case when v_row.match_profile_id is not null then '秘密對象 ' || upper(substr(md5(v_round.round_key || least(me.id::text, v_row.match_profile_id::text) || greatest(me.id::text, v_row.match_profile_id::text)), 1, 4)) else null end
    ) else null end,
    'total_days', v_total,
    'streak', v_streak,
    'bonus', v_bonus,
    'days_to_bonus', greatest(0, 3 - v_total)
  );
end;
$$;
create or replace function public.open_preheat_box(p_round_key text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_round public.rounds%rowtype;
  me public.profiles%rowtype;
  v_now timestamptz := now();
  v_day date := (now() at time zone 'Asia/Hong_Kong')::date;
  v_qa boolean;
  v_try integer := 0;
  v_cand uuid;
  v_pers text;
  v_score integer;
  v_ans_label text;
  v_ans_day date;
  v_prompt text;
  v_seq integer;
  v_idx integer;
begin
  select * into v_round from public.rounds r
  where (p_round_key is not null and r.round_key = p_round_key) or (p_round_key is null and r.is_active)
  order by r.is_active desc, r.starts_at desc limit 1;
  if v_round.round_key is null then raise exception 'round_unavailable' using errcode = '42501'; end if;
  -- v195 恆常開放：正式屆每日配對持續到 2027-03-30 23:59:59 HKT；qa_ 屆沿用模擬日期
  if left(v_round.round_key, 3) = 'qa_' then
    if v_now < v_round.starts_at or v_now >= v_round.mutual_closes_at then raise exception 'preheat_closed' using errcode = '42501'; end if;
  else
    if v_now >= timestamptz '2027-03-30 15:59:59+00' then raise exception 'preheat_closed' using errcode = '42501'; end if;
  end if;
  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null limit 1;
  if me.id is null then raise exception 'profile_required' using errcode = '42501'; end if;

  if exists (select 1 from public.round_preheat_opens o where o.round_key = v_round.round_key and o.profile_id = me.id and o.day_date = v_day) then
    return public.get_preheat_state(v_round.round_key);
  end if;

  v_qa := left(v_round.round_key, 3) = 'qa_';
  -- 揀對象：異性、今屆有入池、活躍、合拍度最高；優先今日答過紙仔題（其次最近有答）；盡量唔重複之前拆過嘅人
  for v_try in 1..2 loop
    v_cand := null; v_pers := null; v_score := null; v_ans_label := null; v_ans_day := null;
    select p.id, p.personality_self, fit.score, ans.body, ans.day_date
      into v_cand, v_pers, v_score, v_ans_label, v_ans_day
    from public.profiles p
    join public.round_optins o on o.round_key = v_round.round_key and o.profile_id = p.id
    cross join lateral public.christmas_fit(me, p,
      cardinality(array(select unnest(coalesce(p.interests, '{}'::text[])) intersect select unnest(coalesce(me.interests, '{}'::text[]))))) fit
    left join lateral (
      select a.body, a.day_date from public.round_daily_answers a
      where a.round_key = v_round.round_key and a.profile_id = p.id and a.choice is not null
      order by (a.day_date = v_day) desc, a.day_date desc limit 1
    ) ans on true
    where p.id <> me.id
      and p.owner_id is not null
      and p.consented_at is not null
      and not p.is_hidden and not p.matching_paused
      and coalesce(p.is_test, false) = v_qa
      and p.gender <> me.gender
      and (me.looking_for = '唔拘' or me.looking_for = p.gender)
      and (p.looking_for = '唔拘' or p.looking_for = me.gender)
      and not exists (
        select 1 from public.profile_blocks b
        where (b.blocker_profile = me.id and b.blocked_profile = p.id)
           or (b.blocker_profile = p.id and b.blocked_profile = me.id)
      )
      and (v_try = 2 or not exists (
        select 1 from public.round_preheat_opens po
        where po.round_key = v_round.round_key and po.profile_id = me.id and po.match_profile_id = p.id
      ))
    order by (p.last_seen_at is not null and p.last_seen_at >= greatest(v_round.starts_at, now() - interval '7 days')) desc,
      (ans.day_date = v_day) desc nulls last,
      ans.day_date desc nulls last,
      fit.score desc,
      md5(p.id::text || v_day::text || v_round.round_key)
    limit 1;
    exit when v_cand is not null;
  end loop;

  if v_cand is null then
    raise exception 'preheat_no_candidate' using errcode = '42501';
  end if;

  if v_ans_label is not null and v_ans_day is not null
     and v_round.daily_prompts is not null and jsonb_typeof(v_round.daily_prompts) = 'array'
     and jsonb_array_length(v_round.daily_prompts) > 0 then
    v_seq := 1 + floor(extract(epoch from (((v_ans_day + time '12:00') at time zone 'Asia/Hong_Kong') - v_round.starts_at)) / 86400)::integer;
    v_idx := ((greatest(v_seq, 1) - 1) % jsonb_array_length(v_round.daily_prompts));
    if jsonb_typeof(v_round.daily_prompts -> v_idx) = 'object' then
      v_prompt := v_round.daily_prompts -> v_idx ->> 'q';
    else
      v_prompt := v_round.daily_prompts ->> v_idx;
    end if;
    -- 保證題目同答案屬同一條題目（舊資料／跨日都唔會錯配）
    if v_ans_label is not null and v_prompt is not null and jsonb_typeof(v_round.daily_prompts -> v_idx) = 'object'
       and not ((v_round.daily_prompts -> v_idx -> 'opts') ? v_ans_label) then
      select p_item ->> 'q' into v_prompt
      from jsonb_array_elements(v_round.daily_prompts) p_item
      where jsonb_typeof(p_item) = 'object' and (p_item -> 'opts') ? v_ans_label
      limit 1;
      if v_prompt is null then
        select p_item ->> 'prompt' into v_prompt
        from jsonb_array_elements(v_round.daily_prompts) p_item
        where jsonb_typeof(p_item) = 'object' and (p_item -> 'opts') ? v_ans_label
        limit 1;
      end if;
    end if;
  end if;

  insert into public.round_preheat_opens (round_key, profile_id, day_date, match_profile_id, score, personality_self, answer_label, answer_prompt, created_at)
  values (v_round.round_key, me.id, v_day, v_cand, greatest(0, least(100, coalesce(v_score, 0))), v_pers, left(v_ans_label, 200), left(v_prompt, 300), now())
  on conflict (round_key, profile_id, day_date) do nothing;

  return public.get_preheat_state(v_round.round_key);
end;
$$;
create or replace function public.get_round_center(p_open boolean default false, p_round_key text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_round public.rounds%rowtype;
  me public.profiles%rowtype;
  v_optin timestamptz;
  ranked jsonb;
  eligible uuid[];
  v_slots uuid[];
  v_new uuid[];
  v_max_slots integer := 3;
  v_idx integer := 1;
  v_streak boolean := false;
  box jsonb := '[]'::jsonb;
  waiting jsonb := '[]'::jsonb;
  mutual jsonb := '[]'::jsonb;
  inbox jsonb := '[]'::jsonb;
  opened boolean := false;
  v_now timestamptz := now();
  v_preheat_bonus boolean := false;
  v_preheat_days integer := 0;
  v_auto boolean := false;
  v_prefs timestamptz;
  v_member_type text;
  v_today date;
  v_open_list uuid[];
  v_queue_waiting boolean := false;
  v_daily_cap integer := 2;
begin
  select * into v_round from public.rounds r
  where (p_round_key is not null and r.round_key = p_round_key)
     or (p_round_key is null and r.is_active)
  order by r.is_active desc, r.starts_at desc
  limit 1;
  if v_round.round_key is null then
    raise exception 'round_unavailable' using errcode = '42501';
  end if;

  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null
  for no key update;
  if me.id is null then
    raise exception 'profile_required' using errcode = '42501';
  end if;
  if (left(v_round.round_key, 3) = 'qa_') <> coalesce(me.is_test, false) then
    raise exception 'profile_required' using errcode = '42501';
  end if;

  -- v192：舊人自動入池（恒常累積池：舊用戶自動參加今屆，沿用上次設定；唔使一㩒確認）
  perform public._auto_enroll_round(v_round.round_key);
  v_today := (v_now at time zone 'Asia/Hong_Kong')::date;

  -- v192：活躍追蹤（每次開 app 最多 15 分鐘寫一次）
  if me.last_seen_at is null or me.last_seen_at < v_now - interval '15 minutes' then
    update public.profiles set last_seen_at = v_now where id = me.id;
    me.last_seen_at := v_now;
  end if;

  select o.opted_in_at, coalesce(o.auto_enrolled, false), o.prefs_updated_at
    into v_optin, v_auto, v_prefs
  from public.round_optins o
  where o.round_key = v_round.round_key and o.profile_id = me.id;
  v_member_type := case when me.created_at < v_round.starts_at then 'old' else 'new' end;

  -- 連續參加 +1 格：上屆（聖誕屆）有開盒，或曾經喺其他屆開過盒
  v_streak := (exists (select 1 from public.christmas_boxes cb where cb.profile_id = me.id)
               or exists (select 1 from public.round_boxes rb
                          where rb.profile_id = me.id and rb.round_key <> v_round.round_key));

  v_preheat_days := (select count(*)::integer from public.round_preheat_opens o
                     where o.round_key = v_round.round_key and o.profile_id = me.id);
  -- v195：累計拆滿 3 日（唔清零）
  v_preheat_bonus := v_preheat_days >= 3;

  v_max_slots := least(8,
    3
    + (case when coalesce(me.bonus_slot_claimed, false) then 1 else 0 end)
    + (case when coalesce(me.share_bonus_unlocked, false) then 2 else 0 end)
    + (case when v_streak then 1 else 0 end)
    + (case when v_preheat_bonus then 1 else 0 end)
    + greatest(0, coalesce(v_round.holiday_bonus_slots, 0))
  );

  -- 未入局：只回傳屆別資料同自己狀態，唔會計算或回傳任何候選人
  if v_optin is null then
    return jsonb_build_object(
      'round', to_jsonb(v_round) - 'is_active',
      'server_now', v_now,
      'opted_in', false,
      'auto_enrolled', v_auto,
      'prefs_updated_at', v_prefs,
      'member_type', v_member_type,
      'last_seen_at', me.last_seen_at,
      'opened', false,
      'box', box,
      'waiting', '[]'::jsonb,
      'mutual', '[]'::jsonb,
      'inbox', '[]'::jsonb,
      'inbox_count', 0,
      'candidate_count', 0,
      'eligible_count', 0,
      'max_slots', v_max_slots,
      'streak_bonus', v_streak,
      'preheat_bonus', v_preheat_bonus,
      'preheat_days', v_preheat_days,
      'holiday_bonus_slots', greatest(0, coalesce(v_round.holiday_bonus_slots, 0)),
      'bonus_slot_claimed', coalesce(me.bonus_slot_claimed, false),
      'share_bonus_unlocked', coalesce(me.share_bonus_unlocked, false),
      'paused', me.matching_paused,
      'hidden', me.is_hidden,
      'female_priority', true,
      'daily_female_exposure_cap', v_daily_cap,
      'queue_waiting', false
    );
  end if;

  select coalesce(jsonb_agg(to_jsonb(r) order by r.position), '[]'::jsonb)
  into ranked
  from public.round_ranked_candidates(v_round.round_key) with ordinality r(
    profile_id, threads_handle, nickname, gender, age_band, self_height, district, smoking, drinking,
    interests, shared_interests, match_score, interest_sent, personality_self, personality_score,
    personality_badge, personality_reasons, mutual, my_open, their_open, handle_platform, recent_active, prior_history, position
  );

  -- 可配對候選人：未互選、未發過興趣、未略過；有人主動傳紙仔／想認識優先
  select array(
    select (r->>'profile_id')::uuid
    from jsonb_array_elements(ranked) r
    where r->>'threads_handle' is null
      and not (r->>'interest_sent')::boolean
      and not exists (
        select 1 from public.round_skips s
        where s.round_key = v_round.round_key and s.profile_id = me.id
          and s.candidate_id = (r->>'profile_id')::uuid
      )
    order by
      (r->>'recent_active')::boolean desc,
      (r->>'prior_history')::boolean asc,
      (case when exists (
        select 1 from public.match_interests mi
        where mi.from_profile = (r->>'profile_id')::uuid and mi.to_profile = me.id
      ) or exists (
        select 1 from public.blind_box_notes bn
        where bn.sender_profile = (r->>'profile_id')::uuid and bn.recipient_profile = me.id
      ) then 1 else 0 end) desc,
      (r->>'match_score')::integer desc,
      jsonb_array_length(r->'shared_interests') desc,
      (r->>'profile_id')::uuid
  ) into eligible;

  -- B2 女仔優先（老闆 2026-12-25 拍板：每位女仔每日最多被派入 2 個男仔盒）
  -- 男仔盒揀候選時，跳過今日已達到 2 個男仔盒上限嘅女仔；女仔盒唔受上限（女仔優先保證有盒開）
  select coalesce(array_agg(e order by ord), '{}'::uuid[]) into v_open_list
  from unnest(eligible) with ordinality as u(e, ord)
  where me.gender <> '男仔'
     or (select count(distinct x.owner_profile_id)
         from public.round_box_exposures x
         where x.round_key = v_round.round_key
           and x.candidate_id = e
           and x.day_date = v_today
           and x.owner_profile_id <> me.id) < v_daily_cap;

  if v_now >= v_round.reveals_at then
    if p_open and not me.matching_paused and not me.is_hidden then
      v_slots := '{}'::uuid[];
      for v_idx in 1..coalesce(cardinality(v_open_list), 0) loop
        exit when cardinality(v_slots) >= v_max_slots;
        v_slots := array_append(v_slots, v_open_list[v_idx]);
      end loop;
      insert into public.round_boxes (round_key, profile_id, opened_at, slots)
      values (v_round.round_key, me.id, v_now, v_slots)
      on conflict (round_key, profile_id) do nothing;
    end if;

    select b.slots into v_slots
    from public.round_boxes b
    where b.round_key = v_round.round_key and b.profile_id = me.id;
    opened := found;

    if opened then
      -- 保留原 slots，只補空位（例如之後領取 BONUS／分享加碼令 max_slots 增加）
      select coalesce(array_agg(e order by ord), '{}'::uuid[]) into v_new
      from unnest(v_slots) with ordinality as u(e, ord)
      where e is not null;

      if cardinality(v_new) < v_max_slots and not me.matching_paused and not me.is_hidden then
        for v_idx in 1..coalesce(cardinality(v_open_list), 0) loop
          exit when cardinality(v_new) >= v_max_slots;
          if not (v_open_list[v_idx] = any(v_new)) then
            v_new := array_append(v_new, v_open_list[v_idx]);
          end if;
        end loop;
      end if;

      if v_new is distinct from v_slots then
        update public.round_boxes
        set slots = v_new
        where round_key = v_round.round_key and profile_id = me.id;
        v_slots := v_new;
      end if;

      -- 記錄男仔盒曝光（用嚟計每日每位女仔最多被派入 2 個男仔盒）
      if me.gender = '男仔' and cardinality(v_slots) > 0 then
        insert into public.round_box_exposures (round_key, owner_profile_id, candidate_id, day_date, created_at)
        select v_round.round_key, me.id, s, v_today, v_now
        from unnest(v_slots) s
        join public.profiles cp on cp.id = s and cp.gender = '女仔'
        on conflict (round_key, owner_profile_id, candidate_id) do nothing;
      end if;

      -- 男仔排隊狀態：有候選人但因為女仔每日曝光上限而未派滿
      v_queue_waiting := (me.gender = '男仔') and (cardinality(v_new) < least(v_max_slots, cardinality(eligible)));

      select coalesce(jsonb_agg((r - 'position' - 'self_height' - 'smoking' - 'drinking' - 'recent_active' - 'prior_history') || jsonb_build_object('slot', slot) order by slot), '[]'::jsonb)
      into box
      from unnest(v_slots) with ordinality b(candidate, slot)
      join jsonb_array_elements(ranked) r on r->>'profile_id' = b.candidate::text
      where r->>'threads_handle' is null
        and not exists (
          select 1 from public.round_skips s
          where s.round_key = v_round.round_key and s.profile_id = me.id and s.candidate_id = b.candidate
        );
    end if;
  end if;

  -- 揭曉前（12/31 20:00 前）絕唔回傳任何身份資料：waiting / mutual / inbox 一律留空
  -- （只會回傳上面嘅 eligible_count 真實人數）
  if v_now >= v_round.reveals_at then
    select coalesce(jsonb_agg(r - 'position' - 'self_height' - 'smoking' - 'drinking' - 'recent_active' - 'prior_history'), '[]'::jsonb) into waiting
    from jsonb_array_elements(ranked) r
    where r->>'threads_handle' is null and (r->>'interest_sent')::boolean
      and not exists (
        select 1 from public.round_skips s
        where s.round_key = v_round.round_key and s.profile_id = me.id
          and s.candidate_id = (r->>'profile_id')::uuid
      );

    select coalesce(jsonb_agg(r - 'position' - 'self_height' - 'smoking' - 'drinking' - 'recent_active' - 'prior_history'), '[]'::jsonb) into mutual
    from jsonb_array_elements(ranked) r
    where r->>'threads_handle' is not null;

    with incoming_threads as (
      select distinct on (n.sender_profile)
        n.sender_profile as other_id,
        n.body as latest_note,
        n.created_at as latest_at
      from public.blind_box_notes n
      where n.recipient_profile = me.id
        and n.created_at >= v_round.starts_at
      order by n.sender_profile, n.created_at desc, n.id desc
    )
    select coalesce(jsonb_agg(z.item order by it.latest_at desc), '[]'::jsonb)
    into inbox
    from incoming_threads it
    left join jsonb_array_elements(ranked) r on r->>'profile_id' = it.other_id::text
    cross join lateral (
      select case when r is not null then (r - 'position' - 'self_height' - 'smoking' - 'drinking' - 'recent_active' - 'prior_history')
        else jsonb_build_object(
          'profile_id', it.other_id, 'threads_handle', null,
          'nickname', '秘密對象 ' || upper(substr(md5(v_round.round_key || least(me.id::text, it.other_id::text) || greatest(me.id::text, it.other_id::text)), 1, 4)),
          'gender', null, 'age_band', null, 'self_height', null, 'district', null, 'smoking', null, 'drinking', null,
          'interests', '[]'::jsonb, 'shared_interests', '[]'::jsonb, 'match_score', 0, 'interest_sent', false,
          'personality_self', null, 'personality_score', 0, 'personality_badge', false, 'personality_reasons', '[]'::jsonb,
          'mutual', false, 'my_open', false, 'their_open', false, 'handle_platform', null, 'preheat_only', true
        ) end || jsonb_build_object(
          'latest_note', case when public.contains_contact_info(it.latest_note) then '（訊息含聯絡資料，已隱藏）' else it.latest_note end,
          'latest_note_at', it.latest_at,
          'unread', exists (
            select 1 from public.blind_box_notes n2
            where n2.sender_profile = it.other_id and n2.recipient_profile = me.id
              and n2.created_at > coalesce((select rd.last_read_at from public.round_note_reads rd
                                            where rd.round_key = v_round.round_key and rd.profile_id = me.id and rd.other_profile = it.other_id), 'epoch'::timestamptz)
          )
        ) as item
    ) z;
  else
    -- 開盒前：只回傳每日配對／紙仔往來（匿名「秘密對象 XXXX」，唔露性別／年齡／地區）
    with incoming_threads as (
      select distinct on (n.sender_profile)
        n.sender_profile as other_id,
        n.body as latest_note,
        n.created_at as latest_at
      from public.blind_box_notes n
      where n.recipient_profile = me.id
        and n.created_at >= v_round.starts_at
      order by n.sender_profile, n.created_at desc, n.id desc
    )
    select coalesce(jsonb_agg(jsonb_build_object(
      'profile_id', it.other_id, 'threads_handle', null,
      'nickname', '秘密對象 ' || upper(substr(md5(v_round.round_key || least(me.id::text, it.other_id::text) || greatest(me.id::text, it.other_id::text)), 1, 4)),
      'gender', null, 'age_band', null, 'self_height', null, 'district', null, 'smoking', null, 'drinking', null,
      'interests', '[]'::jsonb, 'shared_interests', '[]'::jsonb, 'match_score', 0, 'interest_sent', false,
      'personality_self', null, 'personality_score', 0, 'personality_badge', false, 'personality_reasons', '[]'::jsonb,
      'mutual', false, 'my_open', false, 'their_open', false, 'handle_platform', null, 'preheat_only', true,
      'latest_note', case when public.contains_contact_info(it.latest_note) then '（訊息含聯絡資料，已隱藏）' else it.latest_note end,
      'latest_note_at', it.latest_at,
      'unread', exists (
        select 1 from public.blind_box_notes n2
        where n2.sender_profile = it.other_id and n2.recipient_profile = me.id
          and n2.created_at > coalesce((select rd.last_read_at from public.round_note_reads rd
                                        where rd.round_key = v_round.round_key and rd.profile_id = me.id and rd.other_profile = it.other_id), 'epoch'::timestamptz)
      )
    ) order by it.latest_at desc), '[]'::jsonb)
    into inbox
    from incoming_threads it;
  end if;

  return jsonb_build_object(
    'round', to_jsonb(v_round) - 'is_active',
    'server_now', v_now,
    'opted_in', true,
    'opted_in_at', v_optin,
    'auto_enrolled', v_auto,
    'prefs_updated_at', v_prefs,
    'member_type', v_member_type,
    'last_seen_at', me.last_seen_at,
    'opened', opened,
    'box', box,
    'waiting', waiting,
    'mutual', mutual,
    'inbox', inbox,
    'inbox_count', (select count(*)::integer from jsonb_array_elements(inbox) e where coalesce((e->>'unread')::boolean, false)),
    'candidate_count', case when opened then (select count(*)::integer from jsonb_array_elements(box) e where not (coalesce((e->>'mutual')::boolean, false) and (e->>'threads_handle') is null)) else least(v_max_slots, cardinality(eligible)) end,
    'eligible_count', cardinality(eligible),
    'max_slots', v_max_slots,
    'streak_bonus', v_streak,
    'preheat_bonus', v_preheat_bonus,
    'preheat_days', v_preheat_days,
    'holiday_bonus_slots', greatest(0, coalesce(v_round.holiday_bonus_slots, 0)),
    'bonus_slot_claimed', coalesce(me.bonus_slot_claimed, false),
    'share_bonus_unlocked', coalesce(me.share_bonus_unlocked, false),
    'paused', me.matching_paused,
    'hidden', me.is_hidden,
    'female_priority', true,
    'daily_female_exposure_cap', v_daily_cap,
    'queue_waiting', v_queue_waiting
  );
end;
$$;
create or replace function public.get_round_pool_stats(p_round_key text default null)
returns jsonb
language sql stable security definer set search_path = '' as $$
  with r as (
    select * from public.rounds
    where (p_round_key is not null and round_key = p_round_key)
       or (p_round_key is null and is_active)
    order by is_active desc, starts_at desc
    limit 1
  ), pool as (
    select p.gender, o.opted_in_at, p.created_at
    from public.round_optins o
    join r on r.round_key = o.round_key
    join public.profiles p on p.id = o.profile_id
      and p.consented_at is not null
      and not p.is_hidden
      and (case when r.round_key = 'qa_full'
                then (coalesce(p.is_test, false) and p.utm_source = 'qa_snapshot')
                else (not coalesce(p.is_test, false)
                      and coalesce(p.utm_source, '') not in ('qa_sandbox', 'qa_snapshot')
                      and coalesce(p.threads_handle, '') !~* '^@qa_') end)
  )
  select jsonb_build_object(
    'round_key', (select round_key from r),
    'total', count(*),
    'male', count(*) filter (where gender = '男仔'),
    'female', count(*) filter (where gender = '女仔'),
    'today_new', case when (select round_key from r) = 'qa_full' then 0 else count(*) filter (where (created_at at time zone 'Asia/Hong_Kong')::date = (now() at time zone 'Asia/Hong_Kong')::date) end,
    'today_male', case when (select round_key from r) = 'qa_full' then 0 else count(*) filter (where gender = '男仔' and (created_at at time zone 'Asia/Hong_Kong')::date = (now() at time zone 'Asia/Hong_Kong')::date) end,
    'today_female', case when (select round_key from r) = 'qa_full' then 0 else count(*) filter (where gender = '女仔' and (created_at at time zone 'Asia/Hong_Kong')::date = (now() at time zone 'Asia/Hong_Kong')::date) end,
    'is_qa_copy', (select round_key from r) = 'qa_full',
    'snapshot_at', case when (select round_key from r) = 'qa_full' then (select max(created_at) from public.profiles where coalesce(is_test, false) and utm_source = 'qa_snapshot') else null end,
    'as_of', now()
  )
  from pool;
$$;

revoke all on function public.join_active_round(text, text, boolean, text, text, text, text, text) from public, anon, authenticated;
grant execute on function public.join_active_round(text, text, boolean, text, text, text, text, text) to authenticated;
revoke all on function public.get_preheat_state(text) from public, anon, authenticated;
grant execute on function public.get_preheat_state(text) to authenticated;
revoke all on function public.open_preheat_box(text) from public, anon, authenticated;
grant execute on function public.open_preheat_box(text) to authenticated;
revoke all on function public.get_round_center(boolean, text) from public, anon, authenticated;
grant execute on function public.get_round_center(boolean, text) to authenticated;
revoke all on function public.get_round_pool_stats(text) from public, anon, authenticated;
grant execute on function public.get_round_pool_stats(text) to anon, authenticated;

notify pgrst, 'reload schema';


-- v196: P0 數字口徑統一（前台／後台同一個互選對數定義）＋ 私隱講法已於前端/admin更新
-- 定義：真實、已同意、非測試、非隱藏、非 QA 用戶之間嘅互選配對（distinct unordered pair）
create or replace function public.get_mutual_pairs_real()
returns integer
language sql stable security definer set search_path = '' as $$
  select count(distinct least(a.from_profile::text, a.to_profile::text) || '|' || greatest(a.from_profile::text, a.to_profile::text))::integer
  from public.match_interests a
  join public.match_interests b on a.from_profile = b.to_profile and a.to_profile = b.from_profile
  join public.profiles pa on pa.id = a.from_profile
    and pa.owner_id is not null and pa.consented_at is not null
    and not coalesce(pa.is_test, false) and not pa.is_hidden
    and coalesce(pa.utm_source, '') not in ('qa_sandbox', 'qa_snapshot')
    and coalesce(pa.threads_handle, '') !~* '^@qa_'
  join public.profiles pb on pb.id = a.to_profile
    and pb.owner_id is not null and pb.consented_at is not null
    and not coalesce(pb.is_test, false) and not pb.is_hidden
    and coalesce(pb.utm_source, '') not in ('qa_sandbox', 'qa_snapshot')
    and coalesce(pb.threads_handle, '') !~* '^@qa_';
$$;
revoke all on function public.get_mutual_pairs_real() from public, anon, authenticated;

create or replace function public.get_public_highlights()
returns table (mutual_pairs integer, notes_sent integer, opened_users integer, as_of timestamptz)
language sql stable security definer set search_path = '' as $$
select
    (select public.get_mutual_pairs_real()),
    (select count(*)::integer from public.blind_box_notes n
       join public.profiles ps on ps.id = n.sender_profile
         and not coalesce(ps.is_test, false)
         and coalesce(ps.utm_source, '') not in ('qa_sandbox', 'qa_snapshot')
         and coalesce(ps.threads_handle, '') !~* '^@qa_'
       join public.profiles pr on pr.id = n.recipient_profile
         and not coalesce(pr.is_test, false)
         and coalesce(pr.utm_source, '') not in ('qa_sandbox', 'qa_snapshot')
         and coalesce(pr.threads_handle, '') !~* '^@qa_'),
    (select count(*)::integer from public.christmas_boxes cb
       join public.profiles pg on pg.id = cb.profile_id
         and not coalesce(pg.is_test, false)
         and coalesce(pg.utm_source, '') not in ('qa_sandbox', 'qa_snapshot')
         and coalesce(pg.threads_handle, '') !~* '^@qa_'),
    statement_timestamp();
$$;

revoke all on function public.get_public_highlights() from public, anon, authenticated;
grant execute on function public.get_public_highlights() to anon, authenticated;

create or replace function public.admin_get_dashboard(p_passcode text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_summary jsonb;
  v_daily jsonb;
  v_ages jsonb;
  v_districts jsonb;
  v_personalities jsonb;
  v_goals jsonb;
  v_interests jsonb;
  v_utms jsonb;
  v_events jsonb;
begin
  if not public.verify_admin_passcode(p_passcode) then
    raise exception 'unauthorized' using errcode = '42501';
  end if;

  with valid_p as (
    select * from public.profiles
    where owner_id is not null and consented_at is not null
      and not is_hidden and not coalesce(is_test, false)
  )
  select jsonb_build_object(
    'as_of', now(),
    'total_users', (select count(*) from valid_p),
    'male_users', (select count(*) from valid_p where gender = '男仔'),
    'female_users', (select count(*) from valid_p where gender = '女仔'),
    'today_new', (select count(*) from valid_p where consented_at >= date_trunc('day', now() at time zone 'Asia/Hong_Kong') at time zone 'Asia/Hong_Kong'),
    'opened_box_users', (select count(*) from public.christmas_boxes),
    'total_likes_sent', (select count(*) from public.match_interests),
    'mutual_matches', public.get_mutual_pairs_real(),
    'total_notes_sent', (select count(*) from public.blind_box_notes),
    'note_senders', (select count(distinct sender_profile) from public.blind_box_notes),
    'liked_or_noted_but_not_opened', (
      select count(distinct target_id) from (
        select to_profile as target_id from public.match_interests
        union
        select recipient_profile as target_id from public.blind_box_notes
      ) x where not exists (select 1 from public.christmas_boxes cb where cb.profile_id = x.target_id)
    ),
    'bonus_claimed_users', (select count(*) from valid_p where coalesce(bonus_slot_claimed, false)),
    'share_bonus_users', (select count(*) from valid_p where coalesce(share_bonus_unlocked, false)),
    'push_subscribers', (select count(*) from public.match_push_subscriptions),
    'handle_reports', (select count(*) from public.handle_reports),
    'profile_blocks', (select count(*) from public.profile_blocks)
  ) into v_summary;

  select coalesce(jsonb_agg(row_to_json(t) order by t.day asc), '[]'::jsonb) into v_daily
  from (
    select
      to_char(consented_at at time zone 'Asia/Hong_Kong', 'MM/DD') as day,
      count(*)::integer as total,
      count(*) filter (where gender = '男仔')::integer as male,
      count(*) filter (where gender = '女仔')::integer as female
    from public.profiles
    where owner_id is not null and consented_at is not null and not is_hidden and not coalesce(is_test, false)
    group by to_char(consented_at at time zone 'Asia/Hong_Kong', 'YYYY-MM-DD'), to_char(consented_at at time zone 'Asia/Hong_Kong', 'MM/DD')
    order by to_char(consented_at at time zone 'Asia/Hong_Kong', 'YYYY-MM-DD') desc
    limit 10
  ) t;

  select coalesce(jsonb_agg(row_to_json(t) order by t.label asc), '[]'::jsonb) into v_ages
  from (
    select coalesce(age_band, '未填') as label,
      count(*)::integer as total,
      count(*) filter (where gender = '男仔')::integer as male,
      count(*) filter (where gender = '女仔')::integer as female
    from public.profiles
    where owner_id is not null and consented_at is not null and not is_hidden and not coalesce(is_test, false)
    group by coalesce(age_band, '未填')
  ) t;

  select coalesce(jsonb_agg(row_to_json(t) order by t.total desc), '[]'::jsonb) into v_districts
  from (
    select coalesce(district, '未填') as label, count(*)::integer as total
    from public.profiles
    where owner_id is not null and consented_at is not null and not is_hidden and not coalesce(is_test, false)
    group by coalesce(district, '未填')
  ) t;

  select coalesce(jsonb_agg(row_to_json(t) order by t.total desc), '[]'::jsonb) into v_personalities
  from (
    select coalesce(personality_self, '未填') as label, count(*)::integer as total
    from public.profiles
    where owner_id is not null and consented_at is not null and not is_hidden and not coalesce(is_test, false)
    group by coalesce(personality_self, '未填')
  ) t;

  select coalesce(jsonb_agg(row_to_json(t) order by t.total desc), '[]'::jsonb) into v_goals
  from (
    select coalesce(dating_goal, '未填') as label, count(*)::integer as total
    from public.profiles
    where owner_id is not null and consented_at is not null and not is_hidden and not coalesce(is_test, false)
    group by coalesce(dating_goal, '未填')
  ) t;

  select coalesce(jsonb_agg(row_to_json(t) order by t.total desc), '[]'::jsonb) into v_interests
  from (
    select tag as label, count(*)::integer as total
    from public.profiles, unnest(coalesce(interests, '{}'::text[])) as tag
    where owner_id is not null and consented_at is not null and not is_hidden and not coalesce(is_test, false)
    group by tag
    order by count(*) desc
    limit 12
  ) t;

  select coalesce(jsonb_agg(row_to_json(t) order by t.total desc), '[]'::jsonb) into v_utms
  from (
    select coalesce(nullif(trim(utm_source), ''), 'direct') as label, count(*)::integer as total
    from public.profiles
    where owner_id is not null and consented_at is not null and not is_hidden and not coalesce(is_test, false)
    group by coalesce(nullif(trim(utm_source), ''), 'direct')
    order by count(*) desc
    limit 8
  ) t;

  select coalesce(jsonb_agg(row_to_json(t) order by t.total desc), '[]'::jsonb) into v_events
  from (
    select event_name as label, count(*)::integer as total
    from public.analytics_events
    group by event_name
  ) t;

  return jsonb_build_object(
    'summary', v_summary,
    'daily', v_daily,
    'ages', v_ages,
    'districts', v_districts,
    'personalities', v_personalities,
    'goals', v_goals,
    'interests', v_interests,
    'utms', v_utms,
    'events', v_events
  );
end;
$$;
revoke all on function public.admin_get_dashboard(text) from public;
grant execute on function public.admin_get_dashboard(text) to anon, authenticated;

notify pgrst, 'reload schema';
