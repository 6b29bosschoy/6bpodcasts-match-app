-- v213: 「1 月底線下活動」意向（1 月 30 日・詳情即將公佈）
-- 1) profiles 新欄位 offline_jan_interest (nullable boolean: null=未表態, true=有興趣, false=暫時未有興趣) + offline_jan_interest_at
-- 2) RPC set_offline_jan_interest(p_interest boolean)：登入用戶一撳表態／改表態
-- 3) RPC get_my_round_profile：加回 offline_jan_interest / offline_jan_interest_at
-- 4) RPC admin_get_offline_interest(p_passcode text)：後台睇意向統計＋有興趣真實用戶名單（含聯絡方式）
alter table public.profiles
  add column if not exists offline_jan_interest boolean,
  add column if not exists offline_jan_interest_at timestamptz;

create or replace function public.set_offline_jan_interest(p_interest boolean)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  me public.profiles%rowtype;
begin
  if p_interest is null then
    raise exception 'invalid_interest' using errcode = '22023';
  end if;
  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null
  limit 1;
  if me.id is null then
    raise exception 'profile_required' using errcode = '42501';
  end if;
  update public.profiles
     set offline_jan_interest = p_interest,
         offline_jan_interest_at = now(),
         updated_at = now()
   where id = me.id;
  return jsonb_build_object('ok', true, 'offline_jan_interest', p_interest);
end;
$$;
revoke all on function public.set_offline_jan_interest(boolean) from public, anon, authenticated;
grant execute on function public.set_offline_jan_interest(boolean) to authenticated;

create or replace function public.get_my_round_profile()
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  me public.profiles%rowtype;
begin
  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null
  limit 1;
  if me.id is null then
    return null;
  end if;
  return jsonb_build_object(
    'profile_id', me.id,
    'threads_handle', me.threads_handle,
    'handle_platform', coalesce(me.handle_platform, 'threads'),
    'nickname', me.nickname,
    'gender', me.gender,
    'looking_for', me.looking_for,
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
    'last_seen_at', me.last_seen_at,
    'notify_email', me.notify_email,
    'notify_whatsapp', me.notify_whatsapp,
    'offline_2027_priority', me.offline_2027_priority,
    'event_waitlist', me.event_waitlist,
    'event_contact', me.event_contact,
    'offline_jan_interest', me.offline_jan_interest,
    'offline_jan_interest_at', me.offline_jan_interest_at,
    'marketing_consent', me.marketing_consent,
    'partner_share_consent', me.partner_share_consent,
    'consented_at', me.consented_at
  );
end;
$$;
revoke all on function public.get_my_round_profile() from public, anon, authenticated;
grant execute on function public.get_my_round_profile() to authenticated;

create or replace function public.admin_get_offline_interest(p_passcode text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_members jsonb;
  v_interested integer;
  v_interested_f integer;
  v_interested_m integer;
  v_not_interested integer;
  v_unanswered integer;
  v_with_contact integer;
begin
  if not public.verify_admin_passcode(p_passcode) then
    raise exception 'unauthorized' using errcode = '42501';
  end if;

  with real as (
    select p.* from public.profiles p
    where p.owner_id is not null and p.consented_at is not null
      and not p.is_hidden and not coalesce(p.is_test, false)
      and coalesce(p.utm_source, '') not in ('qa_sandbox', 'qa_snapshot')
      and coalesce(p.threads_handle, '') !~* '^@qa_'
  )
  select
    count(*) filter (where offline_jan_interest is true)::integer,
    count(*) filter (where offline_jan_interest is true and gender = '女仔')::integer,
    count(*) filter (where offline_jan_interest is true and gender = '男仔')::integer,
    count(*) filter (where offline_jan_interest is false)::integer,
    count(*) filter (where offline_jan_interest is null)::integer,
    count(*) filter (where offline_jan_interest is true
      and (coalesce(trim(event_contact), '') <> '' or coalesce(trim(notify_whatsapp), '') <> '' or coalesce(trim(notify_email), '') <> ''))::integer
  into v_interested, v_interested_f, v_interested_m, v_not_interested, v_unanswered, v_with_contact
  from real;

  with real as (
    select p.* from public.profiles p
    where p.owner_id is not null and p.consented_at is not null
      and not p.is_hidden and not coalesce(p.is_test, false)
      and coalesce(p.utm_source, '') not in ('qa_sandbox', 'qa_snapshot')
      and coalesce(p.threads_handle, '') !~* '^@qa_'
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'threads_handle', threads_handle,
    'nickname', nickname,
    'gender', gender,
    'age_band', age_band,
    'district', district,
    'contact', coalesce(nullif(trim(event_contact), ''), nullif(trim(notify_whatsapp), ''), nullif(trim(notify_email), '')),
    'event_contact', nullif(trim(event_contact), ''),
    'notify_whatsapp', nullif(trim(notify_whatsapp), ''),
    'notify_email', nullif(trim(notify_email), ''),
    'marketing_consent', coalesce(marketing_consent, false),
    'interested_at', offline_jan_interest_at,
    'last_seen_at', last_seen_at,
    'created_at', created_at
  ) order by offline_jan_interest_at desc nulls last, created_at desc), '[]'::jsonb)
  into v_members
  from real
  where offline_jan_interest is true;

  return jsonb_build_object(
    'ok', true,
    'as_of', now(),
    'interested_total', v_interested,
    'interested_female', v_interested_f,
    'interested_male', v_interested_m,
    'not_interested_total', v_not_interested,
    'unanswered_total', v_unanswered,
    'interested_with_contact', v_with_contact,
    'members', v_members
  );
end;
$$;
revoke all on function public.admin_get_offline_interest(text) from public;
grant execute on function public.admin_get_offline_interest(text) to anon, authenticated;

notify pgrst, 'reload schema';
