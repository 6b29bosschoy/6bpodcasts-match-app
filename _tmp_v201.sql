-- v201: 引擎最小分離 — 節日互選截止／開盒日唔再封每日配對、每日題、飛紙仔（正式屆恆常營運至 2027-03-30 23:59:59 HKT）
-- 注意：除夕盲盒／互選仍然跟屆別 reveals_at / mutual_closes_at；每日配對＋紙仔對話（v200 已放行 preheat 對話）＋每日題＋飛紙仔各自繼續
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
  -- v201 引擎分離：節日互選截止（mutual_closes_at）唔再封每日配對；qa_ 只保留模擬開始時間下限，正式屆恆常開放
  if left(v_round.round_key, 3) = 'qa_' and v_now < v_round.starts_at then return jsonb_build_object('active', false); end if;
  if v_now >= timestamptz '2027-03-30 15:59:59+00' then return jsonb_build_object('active', false); end if;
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
  -- v201 引擎分離：節日互選截止唔封每日配對
  if left(v_round.round_key, 3) = 'qa_' and v_now < v_round.starts_at then raise exception 'preheat_closed' using errcode = '42501'; end if;
  if v_now >= timestamptz '2027-03-30 15:59:59+00' then raise exception 'preheat_closed' using errcode = '42501'; end if;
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

create or replace function public.get_daily_prompt(p_round_key text default null)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_round public.rounds%rowtype;
  me public.profiles%rowtype;
  v_now timestamptz := now();
  v_day date := (now() at time zone 'Asia/Hong_Kong')::date;
  v_seq integer;
  v_idx integer;
  v_item jsonb;
  v_ov integer;
  v_prompt text;
  v_opts jsonb := '[]'::jsonb;
  v_nopts integer := 0;
  v_my_choice integer;
  v_count integer := 0;
  v_my_total integer := 0;
  v_counts jsonb := '[]'::jsonb;
  v_qa boolean;
begin
  select * into v_round from public.rounds r
  where (p_round_key is not null and r.round_key = p_round_key)
     or (p_round_key is null and r.is_active)
  order by r.is_active desc, r.starts_at desc limit 1;
  if v_round.round_key is null then return jsonb_build_object('active', false); end if;
  -- v201 引擎分離：每日紙仔題唔再跟開盒日截止；qa_ 保留模擬開始時間下限，正式屆恆常開放（至 2027-03-30）
  if left(v_round.round_key, 3) = 'qa_' and v_now < v_round.starts_at then return jsonb_build_object('active', false); end if;
  if v_now >= timestamptz '2027-03-30 15:59:59+00' then return jsonb_build_object('active', false); end if;
  if v_round.daily_prompts is null or jsonb_typeof(v_round.daily_prompts) <> 'array' or jsonb_array_length(v_round.daily_prompts) = 0 then
    return jsonb_build_object('active', false);
  end if;

  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null limit 1;
  if me.id is null then return jsonb_build_object('active', false); end if;

  v_seq := 1 + floor(extract(epoch from (v_now - v_round.starts_at)) / 86400)::integer;
  v_idx := ((v_seq - 1) % jsonb_array_length(v_round.daily_prompts));
  -- 後台可指定某一日題目（daily_prompt_overrides: {'YYYY-MM-DD': index}）
  begin
    v_ov := (v_round.daily_prompt_overrides ->> v_day::text)::integer;
    if v_ov is not null and v_ov >= 0 and v_ov < jsonb_array_length(v_round.daily_prompts) then v_idx := v_ov; end if;
  exception when others then null; end;
  v_item := v_round.daily_prompts -> v_idx;
  if jsonb_typeof(v_item) = 'object' then
    v_prompt := coalesce(v_item ->> 'q', v_item ->> 'prompt', '');
    v_opts := coalesce(v_item -> 'opts', '[]'::jsonb);
  elsif jsonb_typeof(v_item) = 'string' then
    v_prompt := v_item #>> '{}';
  else
    v_prompt := '';
  end if;
  v_nopts := jsonb_array_length(v_opts);

  v_qa := left(v_round.round_key, 3) = 'qa_';
  select a.choice into v_my_choice from public.round_daily_answers a
    where a.round_key = v_round.round_key and a.profile_id = me.id and a.day_date = v_day
      and a.choice is not null;
  select count(*) into v_count from public.round_daily_answers a
    join public.profiles p2 on p2.id = a.profile_id
    where a.round_key = v_round.round_key and a.day_date = v_day
      and a.choice is not null
      and coalesce(p2.is_test, false) = v_qa;

  if v_my_choice is not null and v_nopts > 0 then
    select coalesce(jsonb_agg(coalesce(c.cnt, 0) order by g.idx), '[]'::jsonb) into v_counts
    from generate_series(0, v_nopts - 1) as g(idx)
    left join (
      select a.choice as idx, count(*)::integer as cnt
      from public.round_daily_answers a
      join public.profiles p2 on p2.id = a.profile_id
      where a.round_key = v_round.round_key and a.day_date = v_day
        and a.choice is not null
        and coalesce(p2.is_test, false) = v_qa
      group by a.choice
    ) c on c.idx = g.idx;
  end if;

  select count(*) into v_my_total from public.round_daily_answers
    where round_key = v_round.round_key and profile_id = me.id and choice is not null;

  return jsonb_build_object(
    'active', true,
    'round_key', v_round.round_key,
    'day', v_day,
    'seq', v_seq,
    'prompt', v_prompt,
    'options', v_opts,
    'my_choice', v_my_choice,
    'answered_count', v_count,
    'counts', v_counts,
    'my_total', v_my_total
  );
end;
$$;

create or replace function public.submit_daily_answer(p_choice integer, p_round_key text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_round public.rounds%rowtype;
  me public.profiles%rowtype;
  v_day date := (now() at time zone 'Asia/Hong_Kong')::date;
  v_seq integer;
  v_idx integer;
  v_item jsonb;
  v_ov integer;
  v_opts jsonb := '[]'::jsonb;
  v_n integer := 0;
  v_label text;
begin
  select * into v_round from public.rounds r
  where (p_round_key is not null and r.round_key = p_round_key)
     or (p_round_key is null and r.is_active)
  order by r.is_active desc, r.starts_at desc limit 1;
  if v_round.round_key is null then raise exception 'round_unavailable' using errcode = '42501'; end if;
  -- v201 引擎分離：每日紙仔題唔再跟開盒日截止
  if left(v_round.round_key, 3) = 'qa_' and now() < v_round.starts_at then raise exception 'daily_closed' using errcode = '42501'; end if;
  if now() >= timestamptz '2027-03-30 15:59:59+00' then raise exception 'daily_closed' using errcode = '42501'; end if;
  if v_round.daily_prompts is null or jsonb_typeof(v_round.daily_prompts) <> 'array' or jsonb_array_length(v_round.daily_prompts) = 0 then
    raise exception 'daily_inactive' using errcode = '42501';
  end if;

  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null limit 1;
  if me.id is null then raise exception 'profile_required' using errcode = '42501'; end if;

  v_seq := 1 + floor(extract(epoch from (now() - v_round.starts_at)) / 86400)::integer;
  v_idx := ((v_seq - 1) % jsonb_array_length(v_round.daily_prompts));
  begin
    v_ov := (v_round.daily_prompt_overrides ->> v_day::text)::integer;
    if v_ov is not null and v_ov >= 0 and v_ov < jsonb_array_length(v_round.daily_prompts) then v_idx := v_ov; end if;
  exception when others then null; end;
  v_item := v_round.daily_prompts -> v_idx;
  if jsonb_typeof(v_item) = 'object' then
    v_opts := coalesce(v_item -> 'opts', '[]'::jsonb);
  end if;
  v_n := jsonb_array_length(v_opts);
  if p_choice is null or p_choice < 0 or p_choice >= v_n then
    raise exception 'invalid_choice' using errcode = '22023';
  end if;
  v_label := left(v_opts ->> p_choice, 200);

  insert into public.round_daily_answers (round_key, profile_id, day_date, body, choice, created_at)
  values (v_round.round_key, me.id, v_day, v_label, p_choice, now())
  on conflict (round_key, profile_id, day_date) do update
    set body = excluded.body, choice = excluded.choice, created_at = now();

  return jsonb_build_object('ok', true, 'day', v_day, 'choice', p_choice, 'label', v_label);
end;
$$;

create or replace function public.get_fly_state(p_round_key text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_round public.rounds%rowtype;
  me public.profiles%rowtype;
  v_now timestamptz := now();
  v_day date := (now() at time zone 'Asia/Hong_Kong')::date;
  v_active boolean := false;
  v_fly_end timestamptz;
  v_enabled boolean := true;
  v_thread public.round_fly_threads%rowtype;
  v_other public.profiles%rowtype;
  v_msgs jsonb := '[]'::jsonb;
  v_my_count integer := 0;
  v_total integer := 0;
  v_last_mine boolean := false;
  v_today jsonb := null;
  v_incoming jsonb := '[]'::jsonb;
  v_outgoing jsonb := '[]'::jsonb;
  v_qa boolean;
begin
  select * into v_round from public.rounds r
  where (p_round_key is not null and r.round_key = p_round_key) or (p_round_key is null and r.is_active)
  order by r.is_active desc, r.starts_at desc limit 1;
  if v_round.round_key is null then return jsonb_build_object('active', false); end if;

  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null limit 1;
  if me.id is null then return jsonb_build_object('active', false); end if;
  if not exists (select 1 from public.round_optins o where o.round_key = v_round.round_key and o.profile_id = me.id) then
    return jsonb_build_object('active', false);
  end if;

  v_qa := left(v_round.round_key, 3) = 'qa_';
  v_enabled := not exists (select 1 from public.round_fly_optout x where x.round_key = v_round.round_key and x.profile_id = me.id);
  -- 飛紙仔恒常化：正式屆去到 2027-03-30 23:59:59 HKT（QA 屆跟模擬互選截止方便測試）
  -- v201 引擎分離：飛紙仔唔再跟節日互選截止；qa_ 只保留模擬開始時間下限
  v_fly_end := timestamptz '2027-03-30 15:59:59+00';
  v_active := (case when left(v_round.round_key, 3) = 'qa_' then v_now >= v_round.starts_at else true end) and v_now < v_fly_end;

  -- 今日我發起嘅 thread：冇就隨機派一位異性（招募期內、未關閉接收）
  select * into v_thread from public.round_fly_threads t
  where t.round_key = v_round.round_key and t.day_date = v_day and t.initiator_profile = me.id;

  if v_thread.id is null and v_active and v_enabled then
    select p.* into v_other from public.profiles p
    where p.id <> me.id
      and p.owner_id is not null and p.consented_at is not null
      and p.is_hidden = false and not p.matching_paused
      and coalesce(p.is_test, false) = v_qa
      and p.gender <> me.gender
      and exists (select 1 from public.round_optins o where o.round_key = v_round.round_key and o.profile_id = p.id)
      and not exists (select 1 from public.round_fly_optout x where x.round_key = v_round.round_key and x.profile_id = p.id)
      and not exists (select 1 from public.profile_blocks b
                      where (b.blocker_profile = me.id and b.blocked_profile = p.id)
                         or (b.blocker_profile = p.id and b.blocked_profile = me.id))
      and not exists (select 1 from public.round_fly_threads t2
                      where t2.round_key = v_round.round_key
                        and ((t2.initiator_profile = me.id and t2.partner_profile = p.id)
                          or (t2.initiator_profile = p.id and t2.partner_profile = me.id)))
    order by random()
    limit 1;
    if v_other.id is not null then
      insert into public.round_fly_threads (round_key, day_date, initiator_profile, partner_profile)
      values (v_round.round_key, v_day, me.id, v_other.id)
      returning * into v_thread;
    end if;
  end if;

  -- 已封鎖／被對方封鎖：今日呢張紙仔即時收起（雙方都唔會再見到）
  if v_thread.id is not null and exists (
    select 1 from public.profile_blocks b
    where (b.blocker_profile = me.id and b.blocked_profile = v_thread.partner_profile)
       or (b.blocker_profile = v_thread.partner_profile and b.blocked_profile = me.id)
  ) then
    v_thread := null;
  end if;

  if v_thread.id is not null then
    select coalesce(jsonb_agg(jsonb_build_object('from_me', m.sender_profile = me.id, 'body', m.body, 'at', m.created_at) order by m.id), '[]'::jsonb),
           count(*) filter (where m.sender_profile = me.id), count(*)
      into v_msgs, v_my_count, v_total
    from public.round_fly_messages m where m.thread_id = v_thread.id;
    select (m.sender_profile = me.id) into v_last_mine
    from public.round_fly_messages m where m.thread_id = v_thread.id order by m.id desc limit 1;
    v_last_mine := coalesce(v_last_mine, false);
    select p.* into v_other from public.profiles p where p.id = v_thread.partner_profile;
    v_today := jsonb_build_object(
      'id', v_thread.id,
      'day', v_thread.day_date,
      'other', jsonb_build_object('code', '紙仔旅人 ' || upper(substr(md5(v_thread.id::text), 1, 4))),
      'messages', v_msgs,
      'my_count', v_my_count,
      'total', v_total,
      'sealed', v_thread.sealed,
      'is_initiator', true,
      'mutual', (exists (select 1 from public.match_interests mi where mi.from_profile = me.id and mi.to_profile = v_other.id) and exists (select 1 from public.match_interests mi where mi.from_profile = v_other.id and mi.to_profile = me.id)),
      'my_interest', exists (select 1 from public.match_interests mi where mi.from_profile = me.id and mi.to_profile = v_other.id),
      'their_interest', exists (select 1 from public.match_interests mi where mi.from_profile = v_other.id and mi.to_profile = me.id),
      'both_sent', (exists (select 1 from public.round_fly_messages m where m.thread_id = v_thread.id and m.sender_profile = me.id) and exists (select 1 from public.round_fly_messages m where m.thread_id = v_thread.id and m.sender_profile <> me.id)),
      'my_open', exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = me.id and c.target_profile = v_other.id),
      'their_open', exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = v_other.id and c.target_profile = me.id),
      'threads_handle', case when exists (select 1 from public.match_interests mi where mi.from_profile = me.id and mi.to_profile = v_other.id) and exists (select 1 from public.match_interests mi where mi.from_profile = v_other.id and mi.to_profile = me.id) and exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = me.id and c.target_profile = v_other.id) and exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = v_other.id and c.target_profile = me.id) then v_other.threads_handle end,
      'handle_platform', case when exists (select 1 from public.match_interests mi where mi.from_profile = me.id and mi.to_profile = v_other.id) and exists (select 1 from public.match_interests mi where mi.from_profile = v_other.id and mi.to_profile = me.id) and exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = me.id and c.target_profile = v_other.id) and exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = v_other.id and c.target_profile = me.id) then coalesce(v_other.handle_platform, 'threads') end,
      'can_send', (not v_thread.sealed) and v_active and (v_total = 0 or not v_last_mine) and (v_my_count < 6)
    );
  end if;

  select coalesce(jsonb_agg(x.j order by x.created_at desc), '[]'::jsonb) into v_incoming
  from (
    select t.created_at,
      jsonb_build_object(
        'id', t.id,
        'day', t.day_date,
        'other', jsonb_build_object('code', '紙仔旅人 ' || upper(substr(md5(t.id::text), 1, 4))),
        'messages', coalesce((select jsonb_agg(jsonb_build_object('from_me', m.sender_profile = me.id, 'body', m.body, 'at', m.created_at) order by m.id)
                              from public.round_fly_messages m where m.thread_id = t.id), '[]'::jsonb),
        'my_count', (select count(*) from public.round_fly_messages m where m.thread_id = t.id and m.sender_profile = me.id),
        'total', (select count(*) from public.round_fly_messages m where m.thread_id = t.id),
        'sealed', t.sealed,
        'is_initiator', false,
        'mutual', (exists (select 1 from public.match_interests mi where mi.from_profile = me.id and mi.to_profile = op.id) and exists (select 1 from public.match_interests mi where mi.from_profile = op.id and mi.to_profile = me.id)),
        'my_interest', exists (select 1 from public.match_interests mi where mi.from_profile = me.id and mi.to_profile = op.id),
        'their_interest', exists (select 1 from public.match_interests mi where mi.from_profile = op.id and mi.to_profile = me.id),
        'both_sent', (exists (select 1 from public.round_fly_messages m2 where m2.thread_id = t.id and m2.sender_profile = me.id) and exists (select 1 from public.round_fly_messages m2 where m2.thread_id = t.id and m2.sender_profile <> me.id)),
        'my_open', exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = me.id and c.target_profile = op.id),
        'their_open', exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = op.id and c.target_profile = me.id),
        'threads_handle', case when exists (select 1 from public.match_interests mi where mi.from_profile = me.id and mi.to_profile = op.id) and exists (select 1 from public.match_interests mi where mi.from_profile = op.id and mi.to_profile = me.id) and exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = me.id and c.target_profile = op.id) and exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = op.id and c.target_profile = me.id) then op.threads_handle end,
        'handle_platform', case when exists (select 1 from public.match_interests mi where mi.from_profile = me.id and mi.to_profile = op.id) and exists (select 1 from public.match_interests mi where mi.from_profile = op.id and mi.to_profile = me.id) and exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = me.id and c.target_profile = op.id) and exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = op.id and c.target_profile = me.id) then coalesce(op.handle_platform, 'threads') end,
        'can_send', (not t.sealed) and v_active
                    and exists (select 1 from public.round_fly_messages m where m.thread_id = t.id)
                    and (select m.sender_profile <> me.id from public.round_fly_messages m where m.thread_id = t.id order by m.id desc limit 1)
                    and (select count(*) from public.round_fly_messages m where m.thread_id = t.id and m.sender_profile = me.id) < 6
      ) as j
    from public.round_fly_threads t
    join public.profiles op on op.id = t.initiator_profile
    where t.round_key = v_round.round_key and t.partner_profile = me.id
      and exists (select 1 from public.round_fly_messages m where m.thread_id = t.id)
      and not exists (select 1 from public.profile_blocks b
                      where (b.blocker_profile = me.id and b.blocked_profile = op.id)
                         or (b.blocker_profile = op.id and b.blocked_profile = me.id))
  ) x;

  -- 之前日子發起、未封存、未封鎖嘅紙仔（對方隔日回覆都收到）
  select coalesce(jsonb_agg(x.j order by x.created_at desc), '[]'::jsonb) into v_outgoing
  from (
    select t.created_at,
      jsonb_build_object(
        'id', t.id,
        'day', t.day_date,
        'other', jsonb_build_object('code', '紙仔旅人 ' || upper(substr(md5(t.id::text), 1, 4))),
        'messages', coalesce((select jsonb_agg(jsonb_build_object('from_me', m.sender_profile = me.id, 'body', m.body, 'at', m.created_at) order by m.id)
                              from public.round_fly_messages m where m.thread_id = t.id), '[]'::jsonb),
        'my_count', (select count(*) from public.round_fly_messages m where m.thread_id = t.id and m.sender_profile = me.id),
        'total', (select count(*) from public.round_fly_messages m where m.thread_id = t.id),
        'sealed', t.sealed,
        'is_initiator', true,
        'mutual', (exists (select 1 from public.match_interests mi where mi.from_profile = me.id and mi.to_profile = op.id) and exists (select 1 from public.match_interests mi where mi.from_profile = op.id and mi.to_profile = me.id)),
        'my_interest', exists (select 1 from public.match_interests mi where mi.from_profile = me.id and mi.to_profile = op.id),
        'their_interest', exists (select 1 from public.match_interests mi where mi.from_profile = op.id and mi.to_profile = me.id),
        'both_sent', (exists (select 1 from public.round_fly_messages m2 where m2.thread_id = t.id and m2.sender_profile = me.id) and exists (select 1 from public.round_fly_messages m2 where m2.thread_id = t.id and m2.sender_profile <> me.id)),
        'my_open', exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = me.id and c.target_profile = op.id),
        'their_open', exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = op.id and c.target_profile = me.id),
        'threads_handle', case when exists (select 1 from public.match_interests mi where mi.from_profile = me.id and mi.to_profile = op.id) and exists (select 1 from public.match_interests mi where mi.from_profile = op.id and mi.to_profile = me.id) and exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = me.id and c.target_profile = op.id) and exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = op.id and c.target_profile = me.id) then op.threads_handle end,
        'handle_platform', case when exists (select 1 from public.match_interests mi where mi.from_profile = me.id and mi.to_profile = op.id) and exists (select 1 from public.match_interests mi where mi.from_profile = op.id and mi.to_profile = me.id) and exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = me.id and c.target_profile = op.id) and exists (select 1 from public.round_open_consents c where c.round_key = v_round.round_key and c.profile_id = op.id and c.target_profile = me.id) then coalesce(op.handle_platform, 'threads') end,
        'can_send', (not t.sealed) and v_active
                    and (select count(*) from public.round_fly_messages m where m.thread_id = t.id and m.sender_profile = me.id) < 6
                    and coalesce((select m.sender_profile <> me.id from public.round_fly_messages m where m.thread_id = t.id order by m.id desc limit 1), true)
      ) as j
    from public.round_fly_threads t
    join public.profiles op on op.id = t.partner_profile
    where t.round_key = v_round.round_key and t.initiator_profile = me.id
      and (v_thread.id is null or t.id <> v_thread.id)
      and not t.sealed
      and not exists (select 1 from public.profile_blocks b
                      where (b.blocker_profile = me.id and b.blocked_profile = op.id)
                         or (b.blocker_profile = op.id and b.blocked_profile = me.id))
  ) x;

  return jsonb_build_object(
    'round_key', v_round.round_key,
    'active', v_active,
    'enabled', v_enabled,
    'today', v_today,
    'incoming', v_incoming,
    'outgoing', v_outgoing
  );
end;
$$;

create or replace function public.fly_send(p_thread_id uuid, p_body text, p_round_key text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_round public.rounds%rowtype;
  me public.profiles%rowtype;
  v_thread public.round_fly_threads%rowtype;
  v_body text := trim(regexp_replace(coalesce(p_body, ''), '[[:cntrl:]]+', ' ', 'g'));
  v_my_count integer := 0;
  v_total integer := 0;
  v_sealed boolean := false;
  v_other uuid;
  v_scan text;
  v_fly_end timestamptz;
begin
  select * into v_round from public.rounds r
  where (p_round_key is not null and r.round_key = p_round_key) or (p_round_key is null and r.is_active)
  order by r.is_active desc, r.starts_at desc limit 1;
  if v_round.round_key is null then raise exception 'round_unavailable' using errcode = '42501'; end if;
  v_fly_end := timestamptz '2027-03-30 15:59:59+00';
  if left(v_round.round_key, 3) = 'qa_' and now() < v_round.starts_at then raise exception 'fly_closed' using errcode = '42501'; end if;
  if now() >= v_fly_end then raise exception 'fly_closed' using errcode = '42501'; end if;

  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null limit 1;
  if me.id is null then raise exception 'profile_required' using errcode = '42501'; end if;

  select * into v_thread from public.round_fly_threads t
  where t.id = p_thread_id and t.round_key = v_round.round_key
    and (t.initiator_profile = me.id or t.partner_profile = me.id)
  for update;
  if v_thread.id is null then raise exception 'thread_not_found' using errcode = '42501'; end if;
  if v_thread.sealed then raise exception 'fly_sealed' using errcode = '42501'; end if;

  v_other := case when v_thread.initiator_profile = me.id then v_thread.partner_profile else v_thread.initiator_profile end;
  if exists (select 1 from public.profile_blocks b
             where (b.blocker_profile = me.id and b.blocked_profile = v_other)
                or (b.blocker_profile = v_other and b.blocked_profile = me.id)) then
    raise exception 'candidate_unavailable' using errcode = '42501';
  end if;

  if char_length(v_body) < 1 or char_length(v_body) > 120 then
    raise exception 'invalid_note_length' using errcode = '22023';
  end if;
  -- 自動攔截 IG／電話／連結（先將全形數字／符號轉半形，再配對常見寫法）
  v_body := translate(v_body, '０１２３４５６７８９＠．：／＋', '0123456789@.:/+');
  -- P1：中文數字（九一二三四五六七 等）都當數字掃描，唔改原文
  v_scan := translate(v_body, '零〇○一二兩三四五六七八九', '0001223456789');
  if v_scan ~* '(https?://|www\.|\.com|\.hk|\.net|\.org|\.cn|\.me|\.cc|t\.me|wa\.me|bit\.ly|instagram|threads|whatsapp|wechat|weixin|telegram|signal|snapchat|@[a-z0-9_.]{2,})'
     or v_scan ~* '(^|[^a-z])(ig|tg|line|insta|ins|inst|wx|vx|tele|snap|signal)([^a-z]|$)'
     or v_scan ~* '(^|[^a-z])[a-z0-9_.]{2,}[[:space:]]*(dot|點)[[:space:]]*(com|hk|net|org)([^a-z]|$)'
     or v_scan ~ '([0-9][^0-9]*){7,}' then
    raise exception 'contact_blocked' using errcode = '22023';
  end if;

  select count(*) filter (where m.sender_profile = me.id), count(*) into v_my_count, v_total
  from public.round_fly_messages m where m.thread_id = v_thread.id;

  if v_my_count >= 6 then raise exception 'fly_limit_reached' using errcode = '42501'; end if;
  if v_total > 0 and (select (m.sender_profile = me.id)
                      from public.round_fly_messages m where m.thread_id = v_thread.id order by m.id desc limit 1) then
    raise exception 'wait_for_reply' using errcode = '42501';
  end if;

  insert into public.round_fly_messages (thread_id, sender_profile, body)
  values (v_thread.id, me.id, v_body);

  v_total := v_total + 1;
  v_my_count := v_my_count + 1;
  v_sealed := v_total >= 12;
  if v_sealed then update public.round_fly_threads set sealed = true where id = v_thread.id; end if;

  return jsonb_build_object('ok', true, 'sealed', v_sealed, 'my_count', v_my_count, 'total', v_total);
end;
$$;

revoke all on function public.get_preheat_state(text) from public, anon, authenticated;
grant execute on function public.get_preheat_state(text) to authenticated;
revoke all on function public.open_preheat_box(text) from public, anon, authenticated;
grant execute on function public.open_preheat_box(text) to authenticated;
revoke all on function public.get_daily_prompt(text) from public, anon, authenticated;
grant execute on function public.get_daily_prompt(text) to authenticated;
revoke all on function public.submit_daily_answer(integer, text) from public, anon, authenticated;
grant execute on function public.submit_daily_answer(integer, text) to authenticated;
revoke all on function public.get_fly_state(text) from public, anon, authenticated;
grant execute on function public.get_fly_state(text) to authenticated;
revoke all on function public.fly_send(uuid, text, text) from public, anon, authenticated;
grant execute on function public.fly_send(uuid, text, text) to authenticated;

notify pgrst, 'reload schema';
