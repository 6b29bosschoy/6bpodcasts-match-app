-- v202: 後台指標加「今日每日配對人數」（恆常每日配對；唔使等 12/31 開盒）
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
      (select count(*)::integer from public.profile_blocks pb where pb.created_at >= v_now - interval '7 days') as blocks_in_round,
      (select count(distinct po.profile_id)::integer from public.round_preheat_opens po where po.round_key = v_round.round_key and po.day_date = (v_now at time zone 'Asia/Hong_Kong')::date) as daily_match_today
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
    'blocks_in_round', c.blocks_in_round,
    'daily_match_today', c.daily_match_today
  ) into v_out
  from counters c;
  return v_out;
end;
$$;

revoke all on function public.admin_get_round_metrics(text, text) from public;
grant execute on function public.admin_get_round_metrics(text, text) to anon, authenticated;

notify pgrst, 'reload schema';
