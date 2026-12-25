-- v197：後台修正
-- 1) admin_get_daily_stats：sum(text) → sum(x::integer)（修 ❌ function sum(text) does not exist）
-- 2) admin_get_consent_list：排除測試／QA 帳號（is_test、qa_sandbox、qa_snapshot、@qa 開頭 handle）
create or replace function public.admin_get_daily_stats(p_passcode text, p_round_key text, p_date date default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_round public.rounds%rowtype;
  v_day date := coalesce(p_date, (now() at time zone 'Asia/Hong_Kong')::date);
  v_n integer;
  v_seq integer;
  v_idx integer;
  v_ov integer;
  v_item jsonb;
  v_prompt text;
  v_opts jsonb := '[]'::jsonb;
  v_qa boolean;
  v_counts jsonb := '[]'::jsonb;
  v_total integer := 0;
begin
  if not public.verify_admin_passcode(p_passcode) then raise exception 'unauthorized' using errcode = '42501'; end if;
  select * into v_round from public.rounds where round_key = p_round_key;
  if v_round.round_key is null then raise exception 'round_not_found' using errcode = '42501'; end if;
  if v_round.daily_prompts is null or jsonb_typeof(v_round.daily_prompts) <> 'array' or jsonb_array_length(v_round.daily_prompts) = 0 then
    return jsonb_build_object('ok', false, 'reason', 'daily_inactive');
  end if;
  v_n := jsonb_array_length(v_round.daily_prompts);
  v_seq := 1 + floor(extract(epoch from (((v_day + time '12:00') at time zone 'Asia/Hong_Kong') - v_round.starts_at)) / 86400)::integer;
  v_idx := ((greatest(v_seq, 1) - 1) % v_n);
  begin
    v_ov := (v_round.daily_prompt_overrides ->> v_day::text)::integer;
    if v_ov is not null and v_ov >= 0 and v_ov < v_n then v_idx := v_ov; end if;
  exception when others then null; end;
  v_item := v_round.daily_prompts -> v_idx;
  if jsonb_typeof(v_item) = 'object' then
    v_prompt := coalesce(v_item ->> 'q', '');
    v_opts := coalesce(v_item -> 'opts', '[]'::jsonb);
  else
    v_prompt := coalesce(v_item #>> '{}', '');
  end if;
  v_qa := left(v_round.round_key, 3) = 'qa_';
  if jsonb_array_length(v_opts) > 0 then
    select coalesce(jsonb_agg(coalesce(c.cnt, 0) order by g.idx), '[]'::jsonb) into v_counts
    from generate_series(0, jsonb_array_length(v_opts) - 1) as g(idx)
    left join (
      select a.choice as idx, count(*)::integer as cnt
      from public.round_daily_answers a
      join public.profiles p2 on p2.id = a.profile_id
      where a.round_key = v_round.round_key and a.day_date = v_day and a.choice is not null
        and coalesce(p2.is_test, false) = v_qa
      group by a.choice
    ) c on c.idx = g.idx;
    select coalesce(sum(x::integer), 0)::integer into v_total from jsonb_array_elements_text(v_counts) as t(x);
  end if;
  return jsonb_build_object(
    'ok', true, 'round_key', v_round.round_key, 'day', v_day,
    'prompt_index', v_idx, 'prompt', v_prompt, 'options', v_opts,
    'counts', v_counts, 'total', v_total,
    'is_override', exists (select 1 from jsonb_object_keys(coalesce(v_round.daily_prompt_overrides, '{}'::jsonb)) k where k = v_day::text)
  );
end;
$$;

create or replace function public.admin_get_consent_list(p_passcode text)
returns table (
  threads_handle text,
  nickname text,
  notify_whatsapp text,
  notify_email text,
  event_contact text,
  marketing_consent boolean,
  marketing_consented_at timestamptz,
  partner_consent boolean,
  partner_consented_at timestamptz,
  offline_2027_priority boolean,
  event_waitlist boolean,
  created_at timestamptz
)
language plpgsql security definer set search_path = '' as $$
begin
  if not public.verify_admin_passcode(p_passcode) then
    raise exception 'unauthorized' using errcode = '42501';
  end if;
  return query
    select p.threads_handle, p.nickname, p.notify_whatsapp, p.notify_email, p.event_contact,
           coalesce(p.marketing_consent, false), p.marketing_consented_at,
           coalesce(p.partner_share_consent, false), p.partner_consented_at,
           coalesce(p.offline_2027_priority, false), coalesce(p.event_waitlist, false), p.created_at
    from public.profiles p
    where p.owner_id is not null and p.consented_at is not null
      -- v197：同意名單／匯出排除測試及 QA 帳號（is_test、qa_sandbox、qa_snapshot、@qa 開頭 handle）
      and not coalesce(p.is_test, false)
      and coalesce(p.utm_source, '') not in ('qa_sandbox', 'qa_snapshot')
      and coalesce(p.threads_handle, '') !~* '^@qa'
      and (coalesce(p.marketing_consent, false) or coalesce(p.partner_share_consent, false)
           or coalesce(p.notify_whatsapp, '') <> '' or coalesce(p.notify_email, '') <> ''
           or coalesce(p.event_contact, '') <> '')
    order by p.updated_at desc;
end;
$$;

revoke all on function public.admin_get_daily_stats(text, text, date) from public;
grant execute on function public.admin_get_daily_stats(text, text, date) to anon, authenticated;
revoke all on function public.admin_get_consent_list(text) from public;
grant execute on function public.admin_get_consent_list(text) to anon, authenticated;

notify pgrst, 'reload schema';
