-- v199: QA 複測 P0 修正（身份洩露／封鎖全域隱藏／後台恒常指標）
-- 1) get_round_center：inbox 過濾已封鎖對象（雙向）；每日配對（preheat）對話未互選前永遠匿名
-- 2) round_ranked_candidates：化名如果等於／似 handle → 互選前顯示「神秘玩家 XXXX」
-- 3) get_preheat_state：每日配對對象被封鎖／檢舉後 result=null
-- 4) admin_get_round_metrics：恆常口徑（活躍＝近 7 日上線；新登記＝今日 HKT；互選率／回覆率／檢舉／封鎖＝近 7 日）
drop function if exists public.round_ranked_candidates(text);
create or replace function public.round_ranked_candidates(p_round_key text)
returns table (
  profile_id uuid,
  threads_handle text,
  nickname text,
  gender text,
  age_band text,
  self_height text,
  district text,
  smoking text,
  drinking text,
  interests text[],
  shared_interests text[],
  match_score integer,
  interest_sent boolean,
  personality_self text,
  personality_score integer,
  personality_badge boolean,
  personality_reasons text[],
  mutual boolean,
  my_open boolean,
  their_open boolean,
  handle_platform text,
  recent_active boolean,
  prior_history boolean
)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id,
    case when outgoing.from_profile is not null and incoming.from_profile is not null
      and exists (select 1 from public.round_open_consents c1 where c1.round_key = r0.round_key and c1.profile_id = me.id and c1.target_profile = p.id)
      and exists (select 1 from public.round_open_consents c2 where c2.round_key = r0.round_key and c2.profile_id = p.id and c2.target_profile = me.id)
      then p.threads_handle end,
    case when lower(regexp_replace(coalesce(p.nickname, ''), '[@[:space:]]', '', 'g')) = lower(regexp_replace(coalesce(p.threads_handle, ''), '^@+', '', ''))
           or p.nickname ~* '@|https?://|instagram\.com|threads\.(com|net)'
      then '神秘玩家 ' || upper(substr(md5(r0.round_key || p.id::text), 1, 4))
      else p.nickname end as nickname,
    p.gender, p.age_band, null::text, p.district, null::text, null::text, -- self_height/smoking/drinking 只作後端計分，唔再回傳
    p.interests, shared.tags,
    fit.score,
    outgoing.from_profile is not null,
    p.personality_self,
    personality.score,
    direction.badge,
    fit.reasons,
    (outgoing.from_profile is not null and incoming.from_profile is not null),
    exists (select 1 from public.round_open_consents c1 where c1.round_key = r0.round_key and c1.profile_id = me.id and c1.target_profile = p.id),
    exists (select 1 from public.round_open_consents c2 where c2.round_key = r0.round_key and c2.profile_id = p.id and c2.target_profile = me.id),
    case when outgoing.from_profile is not null and incoming.from_profile is not null
      and exists (select 1 from public.round_open_consents c1 where c1.round_key = r0.round_key and c1.profile_id = me.id and c1.target_profile = p.id)
      and exists (select 1 from public.round_open_consents c2 where c2.round_key = r0.round_key and c2.profile_id = p.id and c2.target_profile = me.id)
      then coalesce(p.handle_platform, 'threads') end,
    -- v192：活躍優先（今屆有上線過先算 active；閒置帳號排後）
    (p.last_seen_at is not null and p.last_seen_at >= greatest(r0.starts_at, now() - interval '7 days')) as recent_active,
    -- v192：之前配對過（任何舊屆互動：盲盒／略過／想認識／聖誕屆）唔優先：fresh 候選排先
    (
      exists (
        select 1 from public.match_interests x
        where ((x.from_profile = me.id and x.to_profile = p.id) or (x.from_profile = p.id and x.to_profile = me.id))
          and x.created_at < r0.starts_at
      )
      or exists (
        select 1 from public.round_boxes b
        where b.round_key <> r0.round_key
          and (left(b.round_key, 3) = 'qa_') = (left(r0.round_key, 3) = 'qa_')
          and ((b.profile_id = me.id and p.id = any(b.slots)) or (b.profile_id = p.id and me.id = any(b.slots)))
      )
      or exists (
        select 1 from public.round_skips s
        where s.round_key <> r0.round_key
          and (left(s.round_key, 3) = 'qa_') = (left(r0.round_key, 3) = 'qa_')
          and ((s.profile_id = me.id and s.candidate_id = p.id) or (s.profile_id = p.id and s.candidate_id = me.id))
      )
      or (r0.round_key = 'nye_2026' and (
        exists (
          select 1 from public.christmas_boxes cb
          where (cb.profile_id = me.id and p.id = any(cb.slots)) or (cb.profile_id = p.id and me.id = any(cb.slots))
        )
        or exists (
          select 1 from public.christmas_skips cs
          where (cs.profile_id = me.id and cs.candidate_id = p.id) or (cs.profile_id = p.id and cs.candidate_id = me.id)
        )
      ))
    ) as prior_history
  from public.profiles me
  join public.rounds r0 on r0.round_key = p_round_key
  left join lateral (
    select rp.round_key, rp.starts_at, rp.mutual_closes_at
    from public.rounds rp
    where rp.round_key <> r0.round_key
      and (left(rp.round_key, 3) = 'qa_') = (left(r0.round_key, 3) = 'qa_')
      and rp.starts_at < r0.starts_at
    order by rp.starts_at desc limit 1
  ) prev on true
  join public.round_optins mine on mine.round_key = r0.round_key and mine.profile_id = me.id
  join public.profiles p on p.id <> me.id
    and (left(r0.round_key, 3) = 'qa_' or p.owner_id is not null)
    and p.consented_at is not null
    and p.is_hidden = false
    and (case when left(r0.round_key, 3) = 'qa_' then coalesce(p.is_test, false) else not coalesce(p.is_test, false) end)
    and not p.matching_paused
    and p.gender <> me.gender
    and (me.looking_for = '唔拘' or me.looking_for = p.gender)
    and (p.looking_for = '唔拘' or p.looking_for = me.gender)
    and exists (
      select 1 from public.round_optins o
      where o.round_key = r0.round_key and o.profile_id = p.id
    )
    and not exists (
      select 1 from public.profile_blocks blk
      where (blk.blocker_profile = me.id and blk.blocked_profile = p.id)
         or (blk.blocker_profile = p.id and blk.blocked_profile = me.id)
    )
    -- 累積池排除規則（2026-12-25 老闆拍板）：
    -- ・成功互選過 → 永不再派（下面 match_interests 永久排除）
    -- ・封鎖／檢舉 → 永不再派（上面 profile_blocks 雙向永久排除）
    -- ・見過（上一屆盲盒）／略過／想認識但冇回 → 冷卻一屆（只排除緊接上一屆），之後可再出現
    and not (r0.round_key = 'nye_2026' and (
      exists (select 1 from public.christmas_boxes cb where cb.profile_id = me.id and p.id = any(cb.slots))
      or exists (select 1 from public.christmas_skips cs where cs.profile_id = me.id and cs.candidate_id = p.id)
    ))
    and not exists (
      select 1 from public.round_boxes b2
      where b2.profile_id = me.id and b2.round_key = prev.round_key and p.id = any(b2.slots)
    )
    and not exists (
      select 1 from public.round_skips s2
      where s2.profile_id = me.id and s2.round_key = prev.round_key and s2.candidate_id = p.id
    )
    and not exists (
      select 1 from public.match_interests x
      where ((x.from_profile = me.id and x.to_profile = p.id) or (x.from_profile = p.id and x.to_profile = me.id))
        and prev.round_key is not null
        and x.created_at >= prev.starts_at
        and x.created_at <= coalesce(prev.mutual_closes_at, now())
        and not exists (
          select 1 from public.match_interests y
          where y.from_profile = x.to_profile and y.to_profile = x.from_profile
            and y.created_at >= prev.starts_at
        )
    )
    and not exists (
      select 1 from public.match_interests a
      join public.match_interests b
        on a.from_profile = b.to_profile and a.to_profile = b.from_profile
      where a.from_profile = me.id and a.to_profile = p.id
        and greatest(a.created_at, b.created_at) < r0.starts_at
    )
  left join public.match_interests outgoing on outgoing.from_profile = me.id and outgoing.to_profile = p.id
  left join public.match_interests incoming on incoming.from_profile = p.id and incoming.to_profile = me.id
  cross join lateral (select array(select unnest(p.interests) intersect select unnest(me.interests)) as tags) shared
  cross join lateral (
    select
      case
        when me.personality_want is null or p.personality_self is null then 0
        when p.personality_self = me.personality_want[1] then 30
        when p.personality_self = me.personality_want[2] then 24
        when me.personality_want = array['any']::text[] then 10
        when p.personality_self = 'flexible' then 15
        else 0
      end as out_score,
      case
        when p.personality_want is null or me.personality_self is null then 0
        when me.personality_self = p.personality_want[1] then 30
        when me.personality_self = p.personality_want[2] then 24
        when p.personality_want = array['any']::text[] then 10
        when me.personality_self = 'flexible' then 15
        else 0
      end as back_score,
      (
        p.personality_self is not null
        and me.personality_self is not null
        and p.personality_self = any (coalesce(me.personality_want, '{}'::text[]))
        and me.personality_self = any (coalesce(p.personality_want, '{}'::text[]))
      ) as badge
  ) direction
  cross join lateral (
    select direction.out_score + direction.back_score
      + case when direction.badge then 20 else 0 end as score
  ) personality
  cross join lateral public.christmas_fit(me, p, cardinality(shared.tags)) fit
  where me.owner_id = auth.uid()
    and me.consented_at is not null
    and not me.matching_paused
    and not me.is_hidden
    and (case when left(r0.round_key, 3) = 'qa_' then coalesce(me.is_test, false) else not coalesce(me.is_test, false) end)
    and (fit.score > 0 or outgoing.from_profile is not null)
  order by (outgoing.from_profile is not null and incoming.from_profile is not null) desc,
    (incoming.from_profile is not null) desc,
    recent_active desc, prior_history asc,
    fit.score desc, cardinality(shared.tags) desc,
    p.updated_at desc, p.id;
$$;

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

  -- v199：封鎖／檢舉全域雙向隱藏：inbox 移除已封鎖對象
  select coalesce(jsonb_agg(e order by ord), '[]'::jsonb) into inbox
  from jsonb_array_elements(inbox) with ordinality u(e, ord)
  where not exists (
    select 1 from public.profile_blocks blk
    where (blk.blocker_profile = me.id and blk.blocked_profile = (e->>'profile_id')::uuid)
       or (blk.blocker_profile = (e->>'profile_id')::uuid and blk.blocked_profile = me.id)
  );

  -- v199：每日配對（preheat）對話未互選前只顯示匿名代號，唔露化名／年齡／地區／handle
  select coalesce(jsonb_agg(
    case when coalesce((e->>'mutual')::boolean, false) then e
         when exists (
           select 1 from public.round_preheat_opens po
           where po.round_key = v_round.round_key
             and ((po.profile_id = me.id and po.match_profile_id = (e->>'profile_id')::uuid)
               or (po.profile_id = (e->>'profile_id')::uuid and po.match_profile_id = me.id))
         ) then e || jsonb_build_object(
           'nickname', '秘密對象 ' || upper(substr(md5(v_round.round_key || least(me.id::text, e->>'profile_id') || greatest(me.id::text, e->>'profile_id')), 1, 4)),
           'gender', null, 'age_band', null, 'district', null, 'threads_handle', null,
           'interests', '[]'::jsonb, 'shared_interests', '[]'::jsonb, 'personality_self', null,
           'personality_reasons', '[]'::jsonb, 'handle_platform', null, 'preheat_only', true)
         else e end
    order by ord), '[]'::jsonb) into inbox
  from jsonb_array_elements(inbox) with ordinality u(e, ord);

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
    'result', case when v_row.day_date is not null and exists (
        select 1 from public.profile_blocks blk
        where (blk.blocker_profile = me.id and blk.blocked_profile = v_row.match_profile_id)
           or (blk.blocker_profile = v_row.match_profile_id and blk.blocked_profile = me.id)
      ) then null when v_row.day_date is not null then jsonb_build_object(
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

create or replace function public.admin_get_round_metrics(p_passcode text, p_round_key text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_round public.rounds%rowtype;
  v_now timestamptz := now();
  v_active_since timestamptz;
  v_qa boolean;
  v_out jsonb;
begin
  if not public.verify_admin_passcode(p_passcode) then raise exception 'unauthorized' using errcode = '42501'; end if;
  select * into v_round from public.rounds r
  where (p_round_key is not null and r.round_key = p_round_key) or (p_round_key is null and r.is_active)
  order by r.is_active desc, r.starts_at desc limit 1;
  if v_round.round_key is null then raise exception 'round_not_found' using errcode = '42501'; end if;
  v_qa := left(v_round.round_key, 3) = 'qa_';
  v_active_since := v_now - interval '7 days';

  with base as (
    select p.id, p.gender, p.created_at, p.last_seen_at,
      ((p.created_at at time zone 'Asia/Hong_Kong')::date = (v_now at time zone 'Asia/Hong_Kong')::date) as is_new,
      (p.last_seen_at is not null and p.last_seen_at >= v_active_since) as is_active,
      exists (select 1 from public.round_optins o where o.round_key = v_round.round_key and o.profile_id = p.id) as opted_in
    from public.profiles p
    where p.owner_id is not null and p.consented_at is not null
      and coalesce(p.is_test, false) = v_qa
  ), opened as (
    select distinct b.profile_id from public.round_boxes b where b.round_key = v_round.round_key
  ), mutual_users as (
    select distinct a.from_profile as profile_id
    from public.match_interests a
    join public.match_interests b on a.from_profile = b.to_profile and a.to_profile = b.from_profile
    where greatest(a.created_at, b.created_at) >= v_now - interval '7 days'
  ), note_pairs as (
    select least(n.sender_profile::text, n.recipient_profile::text) || '|' || greatest(n.sender_profile::text, n.recipient_profile::text) as pair_key,
      min(n.created_at) as first_at,
      (array_agg(n.sender_profile order by n.created_at, n.id))[1] as first_sender,
      (array_agg(n.recipient_profile order by n.created_at, n.id))[1] as first_recipient
    from public.blind_box_notes n
    where n.created_at >= v_now - interval '7 days'
    group by 1
  ), replies as (
    select np.pair_key,
      exists (select 1 from public.blind_box_notes r
        where r.sender_profile = np.first_recipient and r.recipient_profile = np.first_sender
          and r.created_at >= np.first_at and r.created_at <= np.first_at + interval '48 hours') as replied
    from note_pairs np
  ), counters as (
    select
      (select count(*)::integer from base where is_new and gender = '男仔') as new_male,
      (select count(*)::integer from base where is_new and gender = '女仔') as new_female,
      (select count(*)::integer from base where opted_in and gender = '男仔') as opted_male,
      (select count(*)::integer from base where opted_in and gender = '女仔') as opted_female,
      (select count(*)::integer from base where is_active and gender = '男仔') as active_male,
      (select count(*)::integer from base where is_active and gender = '女仔') as active_female,
      (select count(*)::integer from opened) as opened_users,
      (select count(*)::integer from opened o join base b on b.id = o.profile_id where b.gender = '男仔') as opened_male,
      (select count(*)::integer from opened o join base b on b.id = o.profile_id where b.gender = '女仔') as opened_female,
      (select count(*)::integer from opened o join mutual_users m on m.profile_id = o.profile_id) as opened_with_mutual,
      (select count(*)::integer from mutual_users) as users_with_mutual,
      (select count(*)::integer from note_pairs) as note_pairs_started,
      (select count(*)::integer from replies where replied) as note_pairs_replied,
      (select count(*)::integer from public.handle_reports hr where hr.created_at >= v_now - interval '7 days') as reports_in_round,
      (select count(*)::integer from public.profile_blocks pb where pb.created_at >= v_now - interval '7 days') as blocks_in_round
  )
  select jsonb_build_object(
    'ok', true,
    'round_key', v_round.round_key,
    'round_name', v_round.name,
    'starts_at', v_round.starts_at,
    'as_of', v_now,
    'active_since', v_active_since,
    'definitions', jsonb_build_object(
      'active', '活躍＝近 7 日內有上線（last_seen_at >= 現在 - 7 日）',
      'mutual_rate', '互選率＝已開盒用戶中，近 7 日內至少有一個互選配對嘅比例',
      'reply_rate', '回覆率＝近 7 日開始嘅匿名紙仔對話中，對方 48 小時內有回覆嘅比例；新登記＝今日（香港時間）新登記真實用戶'
    ),
    'new', jsonb_build_object('male', c.new_male, 'female', c.new_female, 'total', c.new_male + c.new_female),
    'opted_in', jsonb_build_object('male', c.opted_male, 'female', c.opted_female, 'total', c.opted_male + c.opted_female),
    'active', jsonb_build_object(
      'male', c.active_male, 'female', c.active_female, 'total', c.active_male + c.active_female,
      'female_ratio', case when (c.active_male + c.active_female) > 0 then round(100.0 * c.active_female / (c.active_male + c.active_female), 1) else null end
    ),
    'opened', jsonb_build_object(
      'male', c.opened_male, 'female', c.opened_female, 'total', c.opened_users,
      'with_mutual', c.opened_with_mutual,
      'mutual_rate', case when c.opened_users > 0 then round(100.0 * c.opened_with_mutual / c.opened_users, 1) else null end
    ),
    'mutual_users', c.users_with_mutual,
    'reply', jsonb_build_object(
      'pairs_started', c.note_pairs_started, 'pairs_replied_within_48h', c.note_pairs_replied,
      'reply_rate', case when c.note_pairs_started > 0 then round(100.0 * c.note_pairs_replied / c.note_pairs_started, 1) else null end
    ),
    'reports_in_round', c.reports_in_round,
    'blocks_in_round', c.blocks_in_round
  ) into v_out
  from counters c;
  return v_out;
end;
$$;

revoke all on function public.round_ranked_candidates(text) from public, anon, authenticated;
grant execute on function public.round_ranked_candidates(text) to authenticated;
revoke all on function public.get_round_center(boolean, text) from public, anon, authenticated;
grant execute on function public.get_round_center(boolean, text) to authenticated;
revoke all on function public.get_preheat_state(text) from public, anon, authenticated;
grant execute on function public.get_preheat_state(text) to authenticated;
revoke all on function public.admin_get_round_metrics(text, text) from public;
grant execute on function public.admin_get_round_metrics(text, text) to anon, authenticated;

notify pgrst, 'reload schema';
