-- =========================================================
-- 6B 路邊配對 V1.7.1：2026 除夕戀愛盲盒（Edition 02）每屆引擎
--
-- 設計原則（換殼唔換引擎）：
--   * 唔改聖誕屆 christmas_* 函數／資料表，正式站 (match.6bpodcasts.com) 零影響
--   * 新增 rounds 設定表（每屆日期／名稱，後台可改）＋ 本屆 state 表（optins / boxes / skips）
--   * 累積池共用：profiles 不變；舊人用 PIN 登入後一㩒 join_active_round 入局
--   * 新一屆日期（老闆 2026-12-24 確認）：
--       招募期      2026-12-26 00:00 HKT
--       截止登記    2026-12-30 23:59:59 HKT
--       開盒        2026-12-31 20:00 HKT
--       截止互選    2027-01-03 23:59:59 HKT
--   * christmas_check_deadline() 改為 round-aware：
--       聖誕屆 12/22–12/27 互選窗到期後，除夕屆仍可登記（12/26–12/30）同互選（12/31 20:00–1/3）
--
-- 執行：Supabase Dashboard → SQL Editor → 貼全段 → Run（同一個 transaction，失敗會全部 rollback）
-- 可重複執行（idempotent）。
-- =========================================================
begin;

-- ---------------------------------------------------------
-- 1) 欄位（通知同線下優先漏斗；v170 未行過，所以喺度補齊）
-- ---------------------------------------------------------
alter table public.profiles
  add column if not exists notify_email text,
  add column if not exists notify_whatsapp text,
  add column if not exists offline_2027_priority boolean not null default false;

alter table public.handle_reports
  add column if not exists detail text;

-- ---------------------------------------------------------
-- 2) 每屆設定（後台可改；一次只有一個 is_active = true）
-- ---------------------------------------------------------
create table if not exists public.rounds (
  round_key text primary key,
  name text not null,
  starts_at timestamptz not null,
  reveals_at timestamptz not null,
  signup_closes_at timestamptz not null,
  mutual_closes_at timestamptz not null,
  is_active boolean not null default false,
  updated_at timestamptz not null default now()
);
alter table public.rounds enable row level security;
revoke all on public.rounds from public, anon, authenticated;

insert into public.rounds (round_key, name, starts_at, reveals_at, signup_closes_at, mutual_closes_at, is_active)
values (
  'nye_2026',
  '2026 除夕戀愛盲盒',
  '2026-12-26T00:00:00+08:00',
  '2026-12-31T20:00:00+08:00',
  '2026-12-30T23:59:59+08:00',
  '2027-01-03T23:59:59+08:00',
  true
)
on conflict (round_key) do update set
  name = excluded.name,
  starts_at = excluded.starts_at,
  reveals_at = excluded.reveals_at,
  signup_closes_at = excluded.signup_closes_at,
  mutual_closes_at = excluded.mutual_closes_at,
  is_active = excluded.is_active,
  updated_at = now();

update public.rounds set is_active = false where round_key <> 'nye_2026' and is_active = true;

-- ---------------------------------------------------------
-- 3) 本屆參加 / 盲盒 / 略過（同聖誕屆 state 完全分開）
-- ---------------------------------------------------------
create table if not exists public.round_optins (
  round_key text not null references public.rounds(round_key) on delete cascade,
  profile_id uuid not null references public.profiles(id) on delete cascade,
  opted_in_at timestamptz not null default now(),
  primary key (round_key, profile_id)
);
alter table public.round_optins enable row level security;
revoke all on public.round_optins from public, anon, authenticated;

create table if not exists public.round_boxes (
  round_key text not null references public.rounds(round_key) on delete cascade,
  profile_id uuid not null references public.profiles(id) on delete cascade,
  opened_at timestamptz not null default now(),
  slots uuid[] not null default '{}'::uuid[],
  primary key (round_key, profile_id)
);
alter table public.round_boxes enable row level security;
revoke all on public.round_boxes from public, anon, authenticated;

create table if not exists public.round_skips (
  round_key text not null references public.rounds(round_key) on delete cascade,
  profile_id uuid not null references public.profiles(id) on delete cascade,
  candidate_id uuid not null references public.profiles(id) on delete cascade,
  skipped_at timestamptz not null default now(),
  primary key (round_key, profile_id, candidate_id)
);
alter table public.round_skips enable row level security;
revoke all on public.round_skips from public, anon, authenticated;

-- ---------------------------------------------------------
-- 4) 截止時間 trigger 改為 round-aware
--    （聖誕屆 12/25 截止登記、12/27 00:00 截止互選之後，除夕屆會喺 12/26–12/30 登記、12/31–1/3 互選）
-- ---------------------------------------------------------
create or replace function public.christmas_check_deadline()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_window record;
  v_round public.rounds%rowtype;
  v_now timestamptz := now();
begin
  select * into v_window from public.christmas_activity_window();
  select * into v_round from public.rounds where is_active order by starts_at desc limit 1;

  if tg_table_name = 'match_interests' then
    -- 聖誕屆互選期（至 12/27 00:00 HKT）
    if v_window.server_now < v_window.interest_ends then
      return new;
    end if;
    -- 現行屆別互選期（開盒後至截止互選）
    if v_round.round_key is not null
       and v_now >= v_round.reveals_at
       and v_now < v_round.mutual_closes_at then
      return new;
    end if;
    raise exception 'interest_closed' using errcode = '42501';
  elsif new.owner_id is not null and new.consented_at is not null then
    -- 聖誕屆登記期（至 12/25 00:00 HKT）
    if v_window.server_now < v_window.registration_ends then
      return new;
    end if;
    -- 現行屆別招募期
    if v_round.round_key is not null
       and v_now >= v_round.starts_at
       and v_now < v_round.signup_closes_at then
      return new;
    end if;
    if tg_op = 'INSERT' then
      if not exists (select 1 from public.profiles p where p.owner_id = new.owner_id and p.consented_at is not null) then
        raise exception 'registration_closed' using errcode = '42501';
      end if;
      return new;
    end if;
    if old.consented_at is null or old.owner_id is null then
      raise exception 'registration_closed' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;

-- ---------------------------------------------------------
-- 5) 公開：現行屆別狀態（伺服器時間、伺服器為準；anon 可讀）
-- ---------------------------------------------------------
create or replace function public.get_active_round()
returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(
    (select jsonb_build_object(
      'round_key', r.round_key,
      'name', r.name,
      'starts_at', r.starts_at,
      'reveals_at', r.reveals_at,
      'signup_closes_at', r.signup_closes_at,
      'mutual_closes_at', r.mutual_closes_at,
      'server_now', now(),
      'phase', case
        when now() < r.starts_at then 'upcoming'
        when now() < r.signup_closes_at then 'recruiting'
        when now() < r.reveals_at then 'locked'
        when now() < r.mutual_closes_at then 'revealed'
        else 'closed' end)
     from public.rounds r
     where r.is_active
     order by r.starts_at desc
     limit 1),
    jsonb_build_object('round_key', null, 'server_now', now(), 'phase', 'none'));
$$;

-- ---------------------------------------------------------
-- 6) 公開：Threads / IG handle 即時重複檢查（第一步用）
-- ---------------------------------------------------------
create or replace function public.check_handle_available(p_handle text)
returns boolean
language sql stable security definer set search_path = '' as $$
  select case
    when coalesce(regexp_replace(trim(p_handle), '^@+', ''), '') !~ '^[A-Za-z0-9_.]{3,30}$' then false
    else not exists (
      select 1 from public.profiles p
      where p.owner_id is not null
        and p.consented_at is not null
        and '@' || lower(regexp_replace(trim(p.threads_handle), '^@+', ''))
            = '@' || lower(regexp_replace(trim(p_handle), '^@+', ''))
    )
  end;
$$;

-- ---------------------------------------------------------
-- 7) 我嘅資料（登入後 reload 用；唔會回傳 PIN hash / owner_id）
-- ---------------------------------------------------------
create or replace function public.get_my_round_profile()
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  me public.profiles%rowtype;
begin
  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null and not coalesce(p.is_test, false)
  limit 1;
  if me.id is null then
    return null;
  end if;
  return jsonb_build_object(
    'profile_id', me.id,
    'threads_handle', me.threads_handle,
    'nickname', me.nickname,
    'gender', me.gender,
    'age_band', me.age_band,
    'self_height', me.self_height,
    'preferred_height', me.preferred_height,
    'preferred_age', me.preferred_age,
    'district', me.district,
    'smoking', me.smoking,
    'drinking', me.drinking,
    'personality_self', me.personality_self,
    'personality_want', me.personality_want,
    'interests', me.interests,
    'dating_goal', me.dating_goal,
    'matching_paused', me.matching_paused,
    'is_hidden', me.is_hidden,
    'notify_email', me.notify_email,
    'notify_whatsapp', me.notify_whatsapp,
    'offline_2027_priority', me.offline_2027_priority,
    'event_waitlist', me.event_waitlist,
    'event_contact', me.event_contact,
    'marketing_consent', me.marketing_consent,
    'partner_share_consent', me.partner_share_consent,
    'consented_at', me.consented_at
  );
end;
$$;

-- ---------------------------------------------------------
-- 8) 一㩒入局（新人登記後自動入局；舊人 PIN 登入後一㩒入局）
-- ---------------------------------------------------------
create or replace function public.join_active_round(
  p_whatsapp text default null,
  p_email text default null,
  p_offline_priority boolean default false,
  p_dating_goal text default null,
  p_preferred_age text default null,
  p_preferred_height text default null,
  p_district text default null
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
  select * into v_round from public.rounds where is_active order by starts_at desc limit 1;
  if v_round.round_key is null then
    raise exception 'round_unavailable' using errcode = '42501';
  end if;
  if v_now < v_round.starts_at then
    raise exception 'round_not_started' using errcode = '42501';
  end if;
  if v_now >= v_round.signup_closes_at then
    raise exception 'registration_closed' using errcode = '42501';
  end if;

  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null and not coalesce(p.is_test, false)
  for update;
  if me.id is null then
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

-- ---------------------------------------------------------
-- 9) 本屆候選人排序（內部用；唔直接對外 grant）
--    - 只配對本屆已入局（round_optins）嘅人
--    - 排除：封鎖（雙向）、聖誕屆見過（christmas_boxes slots / christmas_skips）
--    - 排除：本屆開始前已經互選嘅人（唔好再配已互選）
--    - threads_handle 只會喺雙方互選後先回傳
-- ---------------------------------------------------------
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
  personality_reasons text[]
)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id,
    case when outgoing.from_profile is not null and incoming.from_profile is not null
      then p.threads_handle end,
    p.nickname, p.gender, p.age_band, p.self_height, p.district, p.smoking, p.drinking,
    p.interests, shared.tags,
    fit.score,
    outgoing.from_profile is not null,
    p.personality_self,
    personality.score,
    direction.badge,
    fit.reasons
  from public.profiles me
  join public.rounds r0 on r0.round_key = p_round_key
  join public.round_optins mine on mine.round_key = r0.round_key and mine.profile_id = me.id
  join public.profiles p on p.id <> me.id
    and p.owner_id is not null
    and p.consented_at is not null
    and p.is_hidden = false
    and not coalesce(p.is_test, false)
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
    and not exists (
      select 1 from public.christmas_boxes cb
      where cb.profile_id = me.id and p.id = any(cb.slots)
    )
    and not exists (
      select 1 from public.christmas_skips cs
      where cs.profile_id = me.id and cs.candidate_id = p.id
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
    and not coalesce(me.is_test, false)
    and (fit.score > 0 or outgoing.from_profile is not null)
  order by (outgoing.from_profile is not null and incoming.from_profile is not null) desc,
    (incoming.from_profile is not null) desc,
    fit.score desc, cardinality(shared.tags) desc,
    p.updated_at desc, p.id;
$$;

-- ---------------------------------------------------------
-- 10) 本屆盲盒中心（揭曉前唔回傳任何候選人身份資料，只回傳真實人數）
-- ---------------------------------------------------------
create or replace function public.get_round_center(p_open boolean default false)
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
  box jsonb := '[]'::jsonb;
  waiting jsonb := '[]'::jsonb;
  mutual jsonb := '[]'::jsonb;
  inbox jsonb := '[]'::jsonb;
  opened boolean := false;
  v_now timestamptz := now();
begin
  select * into v_round from public.rounds where is_active order by starts_at desc limit 1;
  if v_round.round_key is null then
    raise exception 'round_unavailable' using errcode = '42501';
  end if;

  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null and not coalesce(p.is_test, false)
  for no key update;
  if me.id is null then
    raise exception 'profile_required' using errcode = '42501';
  end if;

  select o.opted_in_at into v_optin
  from public.round_optins o
  where o.round_key = v_round.round_key and o.profile_id = me.id;

  v_max_slots := least(8,
    3
    + (case when coalesce(me.bonus_slot_claimed, false) then 1 else 0 end)
    + (case when coalesce(me.share_bonus_unlocked, false) then 2 else 0 end)
  );

  -- 未入局：只回傳屆別資料同自己狀態，唔會計算或回傳任何候選人
  if v_optin is null then
    return jsonb_build_object(
      'round', to_jsonb(v_round) - 'is_active',
      'server_now', v_now,
      'opted_in', false,
      'opened', false,
      'box', box,
      'waiting', '[]'::jsonb,
      'mutual', '[]'::jsonb,
      'inbox', '[]'::jsonb,
      'inbox_count', 0,
      'candidate_count', 0,
      'eligible_count', 0,
      'max_slots', v_max_slots,
      'bonus_slot_claimed', coalesce(me.bonus_slot_claimed, false),
      'share_bonus_unlocked', coalesce(me.share_bonus_unlocked, false),
      'paused', me.matching_paused,
      'hidden', me.is_hidden
    );
  end if;

  select coalesce(jsonb_agg(to_jsonb(r) order by r.position), '[]'::jsonb)
  into ranked
  from public.round_ranked_candidates(v_round.round_key) with ordinality r(
    profile_id, threads_handle, nickname, gender, age_band, self_height, district, smoking, drinking,
    interests, shared_interests, match_score, interest_sent, personality_self, personality_score,
    personality_badge, personality_reasons, position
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

  if v_now >= v_round.reveals_at then
    if p_open and not me.matching_paused and not me.is_hidden then
      v_slots := '{}'::uuid[];
      for v_idx in 1..coalesce(cardinality(eligible), 0) loop
        exit when cardinality(v_slots) >= v_max_slots;
        v_slots := array_append(v_slots, eligible[v_idx]);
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
        for v_idx in 1..coalesce(cardinality(eligible), 0) loop
          exit when cardinality(v_new) >= v_max_slots;
          if not (eligible[v_idx] = any(v_new)) then
            v_new := array_append(v_new, eligible[v_idx]);
          end if;
        end loop;
      end if;

      if v_new is distinct from v_slots then
        update public.round_boxes
        set slots = v_new
        where round_key = v_round.round_key and profile_id = me.id;
        v_slots := v_new;
      end if;

      select coalesce(jsonb_agg((r - 'position') || jsonb_build_object('slot', slot) order by slot), '[]'::jsonb)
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
    select coalesce(jsonb_agg(r - 'position'), '[]'::jsonb) into waiting
    from jsonb_array_elements(ranked) r
    where r->>'threads_handle' is null and (r->>'interest_sent')::boolean
      and not exists (
        select 1 from public.round_skips s
        where s.round_key = v_round.round_key and s.profile_id = me.id
          and s.candidate_id = (r->>'profile_id')::uuid
      );

    select coalesce(jsonb_agg(r - 'position'), '[]'::jsonb) into mutual
    from jsonb_array_elements(ranked) r
    where r->>'threads_handle' is not null;

    with incoming_threads as (
      select distinct on (n.sender_profile)
        n.sender_profile as other_id,
        n.body as latest_note,
        n.created_at as latest_at
      from public.blind_box_notes n
      where n.recipient_profile = me.id
      order by n.sender_profile, n.created_at desc, n.id desc
    )
    select coalesce(jsonb_agg((r - 'position') || jsonb_build_object(
      'latest_note', it.latest_note,
      'latest_note_at', it.latest_at
    ) order by it.latest_at desc), '[]'::jsonb)
    into inbox
    from incoming_threads it
    join jsonb_array_elements(ranked) r on r->>'profile_id' = it.other_id::text;
  end if;

  return jsonb_build_object(
    'round', to_jsonb(v_round) - 'is_active',
    'server_now', v_now,
    'opted_in', true,
    'opted_in_at', v_optin,
    'opened', opened,
    'box', box,
    'waiting', waiting,
    'mutual', mutual,
    'inbox', inbox,
    'inbox_count', jsonb_array_length(inbox),
    'candidate_count', case when opened then jsonb_array_length(box) else least(v_max_slots, cardinality(eligible)) end,
    'eligible_count', cardinality(eligible),
    'max_slots', v_max_slots,
    'bonus_slot_claimed', coalesce(me.bonus_slot_claimed, false),
    'share_bonus_unlocked', coalesce(me.share_bonus_unlocked, false),
    'paused', me.matching_paused,
    'hidden', me.is_hidden
  );
end;
$$;

-- ---------------------------------------------------------
-- 11) 想認識
-- ---------------------------------------------------------
create or replace function public.round_save_interest(p_target uuid)
returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_round public.rounds%rowtype;
  v_me uuid;
  v_now timestamptz := now();
begin
  select * into v_round from public.rounds where is_active order by starts_at desc limit 1;
  if v_round.round_key is null then raise exception 'round_unavailable' using errcode = '42501'; end if;

  select p.id into v_me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null and not coalesce(p.is_test, false)
  for no key update;
  if v_me is null then raise exception 'profile_required' using errcode = '42501'; end if;
  if p_target is null or p_target = v_me then raise exception 'candidate_unavailable' using errcode = '42501'; end if;
  if v_now < v_round.reveals_at then raise exception 'not_revealed' using errcode = '42501'; end if;
  if v_now >= v_round.mutual_closes_at then raise exception 'interest_closed' using errcode = '42501'; end if;
  if exists (select 1 from public.match_interests where from_profile = v_me and to_profile = p_target) then
    return;
  end if;
  if not exists (
      select 1 from public.round_boxes b
      where b.round_key = v_round.round_key and b.profile_id = v_me and p_target = any(b.slots)
    )
    or exists (
      select 1 from public.round_skips s
      where s.round_key = v_round.round_key and s.profile_id = v_me and s.candidate_id = p_target
    )
    or exists (
      select 1 from public.profile_blocks blk
      where (blk.blocker_profile = v_me and blk.blocked_profile = p_target)
         or (blk.blocker_profile = p_target and blk.blocked_profile = v_me)
    )
  then
    raise exception 'candidate_unavailable' using errcode = '42501';
  end if;
  if (select count(*) from public.match_interests
      where from_profile = v_me and created_at > now() - interval '24 hours') >= 10 then
    raise exception 'interest_limit_reached';
  end if;
  insert into public.match_interests (from_profile, to_profile)
  values (v_me, p_target)
  on conflict do nothing;
end;
$$;

-- ---------------------------------------------------------
-- 12) 略過 / 15 秒內撤銷
-- ---------------------------------------------------------
create or replace function public.round_skip_candidate(p_target uuid)
returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  v_round public.rounds%rowtype;
  v_me uuid;
begin
  select * into v_round from public.rounds where is_active order by starts_at desc limit 1;
  if v_round.round_key is null then return false; end if;
  select p.id into v_me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null and not coalesce(p.is_test, false)
  for no key update;
  if v_me is null or p_target is null then return false; end if;

  if not exists (
    select 1 from public.round_boxes b
    where b.round_key = v_round.round_key and b.profile_id = v_me and p_target = any(b.slots)
  ) then
    return false;
  end if;

  insert into public.round_skips (round_key, profile_id, candidate_id, skipped_at)
  values (v_round.round_key, v_me, p_target, now())
  on conflict (round_key, profile_id, candidate_id) do nothing;
  return true;
end;
$$;

create or replace function public.round_undo_skip(p_target uuid)
returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  v_round public.rounds%rowtype;
begin
  select * into v_round from public.rounds where is_active order by starts_at desc limit 1;
  if v_round.round_key is null then return false; end if;
  delete from public.round_skips s
  using public.profiles p
  where s.round_key = v_round.round_key
    and s.candidate_id = p_target
    and p.owner_id = auth.uid()
    and p.id = s.profile_id
    and s.skipped_at >= statement_timestamp() - interval '15 seconds';
  return found;
end;
$$;

-- ---------------------------------------------------------
-- 13) 匿名紙仔（盲盒傳紙仔）— 本屆版本
-- ---------------------------------------------------------
create or replace function public.round_send_note(p_target uuid, p_body text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_round public.rounds%rowtype;
  me public.profiles%rowtype;
  v_body text := trim(regexp_replace(coalesce(p_body, ''), '[[:cntrl:]]+', ' ', 'g'));
  v_sent_to_target integer := 0;
  v_replied boolean := false;
  v_sent_24h integer := 0;
  v_note_id bigint;
  v_created_at timestamptz;
  v_exposed boolean := false;
begin
  select * into v_round from public.rounds where is_active order by starts_at desc limit 1;
  if v_round.round_key is null then raise exception 'round_unavailable' using errcode = '42501'; end if;
  if now() >= v_round.mutual_closes_at then raise exception 'interest_closed' using errcode = '42501'; end if;

  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null
    and not p.is_hidden and not p.matching_paused and not coalesce(p.is_test, false)
  for no key update;
  if me.id is null or p_target is null or me.id = p_target then
    raise exception 'profile_required' using errcode = '42501';
  end if;

  if char_length(v_body) < 1 or char_length(v_body) > 80 then
    raise exception 'invalid_note_length' using errcode = '22023';
  end if;

  if exists (
    select 1 from public.profile_blocks blk
    where (blk.blocker_profile = me.id and blk.blocked_profile = p_target)
       or (blk.blocker_profile = p_target and blk.blocked_profile = me.id)
  ) then
    raise exception 'candidate_unavailable' using errcode = '42501';
  end if;

  -- 只可以傳俾自己盲盒入面嘅對象，或者對方曾經傳過紙仔俾我
  select exists (
    select 1 from public.round_boxes b
    where b.round_key = v_round.round_key and b.profile_id = me.id and p_target = any(b.slots)
  ) into v_exposed;

  if not v_exposed and not exists (
    select 1 from public.blind_box_notes where sender_profile = p_target and recipient_profile = me.id
  ) then
    raise exception 'candidate_unavailable' using errcode = '42501';
  end if;

  select count(*) into v_sent_to_target
  from public.blind_box_notes
  where sender_profile = me.id and recipient_profile = p_target;

  if v_sent_to_target >= 5 then
    raise exception 'note_pair_limit_reached' using errcode = '42501';
  end if;

  select exists (
    select 1 from public.blind_box_notes
    where sender_profile = p_target and recipient_profile = me.id
  ) into v_replied;

  if v_sent_to_target >= 1 and not v_replied then
    raise exception 'wait_for_reply' using errcode = '42501';
  end if;

  select count(*) into v_sent_24h
  from public.blind_box_notes
  where sender_profile = me.id and created_at > now() - interval '24 hours';

  if v_sent_24h >= 30 then
    raise exception 'note_limit_reached' using errcode = '42501';
  end if;

  insert into public.blind_box_notes (sender_profile, recipient_profile, body)
  values (me.id, p_target, v_body)
  returning id, created_at into v_note_id, v_created_at;

  return jsonb_build_object('ok', true, 'id', v_note_id, 'body', v_body, 'created_at', v_created_at);
end;
$$;

create or replace function public.round_get_notes(p_target uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_me uuid;
  v_notes jsonb := '[]'::jsonb;
begin
  select id into v_me from public.profiles
  where owner_id = auth.uid() and consented_at is not null;

  if v_me is null or p_target is null or v_me = p_target then
    return '[]'::jsonb;
  end if;

  if exists (
    select 1 from public.profile_blocks blk
    where (blk.blocker_profile = v_me and blk.blocked_profile = p_target)
       or (blk.blocker_profile = p_target and blk.blocked_profile = v_me)
  ) then
    return '[]'::jsonb;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'id', n.id,
    'sender_is_me', (n.sender_profile = v_me),
    'body', n.body,
    'created_at', n.created_at
  ) order by n.created_at asc, n.id asc), '[]'::jsonb)
  into v_notes
  from public.blind_box_notes n
  where (n.sender_profile = v_me and n.recipient_profile = p_target)
     or (n.sender_profile = p_target and n.recipient_profile = v_me);

  return v_notes;
end;
$$;

-- ---------------------------------------------------------
-- 14) 封鎖 / 檢舉（原因 ＋ 可選詳情）
-- ---------------------------------------------------------
create or replace function public.round_block_or_report(
  p_target_profile uuid,
  p_reason text default null,
  p_is_report boolean default false,
  p_detail text default null
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_round public.rounds%rowtype;
  v_me uuid;
  v_target_handle text;
  v_count integer;
  v_allowed boolean := false;
  v_reason text := left(nullif(trim(coalesce(p_reason, '')), ''), 120);
  v_detail text := left(nullif(trim(coalesce(p_detail, '')), ''), 300);
begin
  select * into v_round from public.rounds where is_active order by starts_at desc limit 1;
  if v_round.round_key is null then return false; end if;

  select p.id into v_me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null
  limit 1;
  if v_me is null or p_target_profile is null or v_me = p_target_profile then
    return false;
  end if;
  if coalesce(p_is_report, false) and v_reason is null then
    return false;
  end if;

  select exists (
      select 1 from public.round_boxes b
      where b.round_key = v_round.round_key and b.profile_id = v_me and p_target_profile = any(b.slots)
    )
    or exists (
      select 1 from public.blind_box_notes n
      where (n.sender_profile = v_me and n.recipient_profile = p_target_profile)
         or (n.sender_profile = p_target_profile and n.recipient_profile = v_me)
    )
    or exists (
      select 1 from public.match_interests a
      join public.match_interests b2 on a.from_profile = b2.to_profile and a.to_profile = b2.from_profile
      where a.from_profile = v_me and a.to_profile = p_target_profile
    )
  into v_allowed;
  if not v_allowed then
    return false;
  end if;

  select threads_handle into v_target_handle from public.profiles where id = p_target_profile;
  if v_target_handle is null then
    return false;
  end if;

  insert into public.profile_blocks (blocker_profile, blocked_profile, reason)
  values (v_me, p_target_profile, v_reason)
  on conflict (blocker_profile, blocked_profile) do update set
    reason = coalesce(excluded.reason, public.profile_blocks.reason);

  delete from public.match_interests
  where (from_profile = v_me and to_profile = p_target_profile)
     or (from_profile = p_target_profile and to_profile = v_me);

  if coalesce(p_is_report, false) then
    insert into public.handle_reports (reporter_profile, reported_profile, reported_handle, reason, detail)
    values (v_me, p_target_profile, v_target_handle, v_reason, v_detail)
    on conflict (reporter_profile, reported_profile) do update set
      reason = coalesce(excluded.reason, public.handle_reports.reason),
      detail = coalesce(excluded.detail, public.handle_reports.detail);

    select count(*) into v_count
    from public.handle_reports
    where reported_profile = p_target_profile;

    update public.profiles
    set report_count = v_count,
      is_hidden = is_hidden or (v_count >= 2),
      updated_at = now()
    where id = p_target_profile;
  end if;

  return true;
end;
$$;

-- ---------------------------------------------------------
-- 15) 修改今屆擇偶條件（我的 → 修改設定）
-- ---------------------------------------------------------
create or replace function public.round_update_preferences(
  p_dating_goal text default null,
  p_preferred_age text default null,
  p_preferred_height text default null,
  p_district text default null
)
returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid;
begin
  select p.id into v_me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null and not coalesce(p.is_test, false)
  for update;
  if v_me is null then
    return false;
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

  update public.profiles set
    dating_goal = coalesce(p_dating_goal, dating_goal),
    preferred_age = coalesce(p_preferred_age, preferred_age),
    preferred_height = coalesce(nullif(trim(coalesce(p_preferred_height, '')), ''), preferred_height),
    district = coalesce(p_district, district),
    updated_at = now()
  where id = v_me;

  return true;
end;
$$;

-- ---------------------------------------------------------
-- 16) 後台：每屆設定（用現有 admin passcode 驗證）
-- ---------------------------------------------------------
create or replace function public.admin_update_round(
  p_passcode text,
  p_round_key text,
  p_name text default null,
  p_starts_at timestamptz default null,
  p_reveals_at timestamptz default null,
  p_signup_closes_at timestamptz default null,
  p_mutual_closes_at timestamptz default null,
  p_is_active boolean default null
)
returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if not public.verify_admin_passcode(p_passcode) then
    raise exception 'unauthorized' using errcode = '42501';
  end if;

  update public.rounds set
    name = coalesce(nullif(trim(coalesce(p_name, '')), ''), name),
    starts_at = coalesce(p_starts_at, starts_at),
    reveals_at = coalesce(p_reveals_at, reveals_at),
    signup_closes_at = coalesce(p_signup_closes_at, signup_closes_at),
    mutual_closes_at = coalesce(p_mutual_closes_at, mutual_closes_at),
    is_active = coalesce(p_is_active, is_active),
    updated_at = now()
  where round_key = p_round_key;

  return found;
end;
$$;

-- 同意名單匯出（只限已同意行銷或夥伴分享嘅人；後台用）
create or replace function public.admin_get_consent_list(p_passcode text)
returns table (
  threads_handle text,
  nickname text,
  event_contact text,
  marketing_consented_at timestamptz,
  partner_consented_at timestamptz
)
language plpgsql security definer set search_path = '' as $$
begin
  if not public.verify_admin_passcode(p_passcode) then
    raise exception 'unauthorized' using errcode = '42501';
  end if;
  return query
    select p.threads_handle, p.nickname, p.event_contact,
           p.marketing_consented_at, p.partner_consented_at
    from public.profiles p
    where p.owner_id is not null and p.consented_at is not null
      and (p.marketing_consent = true or p.partner_share_consent = true)
    order by p.updated_at desc;
end;
$$;

-- ---------------------------------------------------------
-- 17) 權限
-- ---------------------------------------------------------
revoke all on function public.round_ranked_candidates(text) from public, anon, authenticated;

revoke all on function public.get_active_round() from public, anon, authenticated;
grant execute on function public.get_active_round() to anon, authenticated;

revoke all on function public.check_handle_available(text) from public, anon, authenticated;
grant execute on function public.check_handle_available(text) to anon, authenticated;

revoke all on function public.get_my_round_profile() from public, anon, authenticated;
grant execute on function public.get_my_round_profile() to authenticated;

revoke all on function public.join_active_round(text, text, boolean, text, text, text, text) from public, anon, authenticated;
grant execute on function public.join_active_round(text, text, boolean, text, text, text, text) to authenticated;

revoke all on function public.get_round_center(boolean) from public, anon, authenticated;
grant execute on function public.get_round_center(boolean) to authenticated;

revoke all on function public.round_save_interest(uuid) from public, anon, authenticated;
grant execute on function public.round_save_interest(uuid) to authenticated;

revoke all on function public.round_skip_candidate(uuid) from public, anon, authenticated;
grant execute on function public.round_skip_candidate(uuid) to authenticated;

revoke all on function public.round_undo_skip(uuid) from public, anon, authenticated;
grant execute on function public.round_undo_skip(uuid) to authenticated;

revoke all on function public.round_send_note(uuid, text) from public, anon, authenticated;
grant execute on function public.round_send_note(uuid, text) to authenticated;

revoke all on function public.round_get_notes(uuid) from public, anon, authenticated;
grant execute on function public.round_get_notes(uuid) to authenticated;

revoke all on function public.round_block_or_report(uuid, text, boolean, text) from public, anon, authenticated;
grant execute on function public.round_block_or_report(uuid, text, boolean, text) to authenticated;

revoke all on function public.round_update_preferences(text, text, text, text) from public, anon, authenticated;
grant execute on function public.round_update_preferences(text, text, text, text) to authenticated;

-- 後台 RPC 用 anon key + passcode（同 v159 admin_get_dashboard 一致）
revoke all on function public.admin_update_round(text, text, text, timestamptz, timestamptz, timestamptz, timestamptz, boolean) from public;
grant execute on function public.admin_update_round(text, text, text, timestamptz, timestamptz, timestamptz, timestamptz, boolean) to anon, authenticated;

revoke all on function public.admin_get_consent_list(text) from public;
grant execute on function public.admin_get_consent_list(text) to anon, authenticated;

commit;
