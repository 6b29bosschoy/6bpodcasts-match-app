-- v200: QA 複測 P0 補漏
-- 1) round_block_or_report：每日配對（preheat）對象都納入可封鎖／檢舉範圍（修「封鎖冇效／對象錯位」）
-- 2) round_send_note：節日互選截止（mutual_closes_at）唔會封每日配對雙方嘅匿名紙仔；正式屆唔再用 starts_at 封紙仔（恆常開放）
create or replace function public.round_block_or_report(
  p_target_profile uuid,
  p_reason text default null,
  p_is_report boolean default false,
  p_detail text default null,
  p_round_key text default null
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
  select * into v_round from public.rounds r
  where (p_round_key is not null and r.round_key = p_round_key)
     or (p_round_key is null and r.is_active)
  order by r.is_active desc, r.starts_at desc
  limit 1;
  if v_round.round_key is null then return false; end if;
  -- 封鎖／檢舉任何時候（包括互選截止後）都可以用：已交換 IG 之後更需要；interest/skip/consent 仍然照鎖。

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
    or exists (
      select 1 from public.round_fly_threads ft
      where ft.round_key = v_round.round_key
        and ((ft.initiator_profile = v_me and ft.partner_profile = p_target_profile)
          or (ft.initiator_profile = p_target_profile and ft.partner_profile = v_me))
    )
    -- v200：每日配對（preheat）對象都可以封鎖／檢舉（之前只認盒子／紙仔／互選／飛紙仔，會 return false）
    or exists (
      select 1 from public.round_preheat_opens po
      where po.round_key = v_round.round_key
        and ((po.profile_id = v_me and po.match_profile_id = p_target_profile)
          or (po.profile_id = p_target_profile and po.match_profile_id = v_me))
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

create or replace function public.round_send_note(p_target uuid, p_body text, p_round_key text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_round public.rounds%rowtype;
  me public.profiles%rowtype;
  v_body text;
  v_mutual boolean := false;
  v_sent_to_target integer := 0;
  v_replied boolean := false;
  v_sent_24h integer := 0;
  v_pair_cap integer;
  v_daily_cap integer;
  v_note_id bigint;
  v_created_at timestamptz;
  v_exposed boolean := false;
  v_both_open boolean := false;
  v_preheat boolean := false;
begin
  select * into v_round from public.rounds r
  where (p_round_key is not null and r.round_key = p_round_key)
     or (p_round_key is null and r.is_active)
  order by r.is_active desc, r.starts_at desc
  limit 1;
  if v_round.round_key is null then raise exception 'round_unavailable' using errcode = '42501'; end if;
  -- v200：正式屆恆常開放，唔再用招募開始時間封鎖紙仔；qa_ 屆沿用模擬時間
  if left(v_round.round_key, 3) = 'qa_' and now() < v_round.starts_at then raise exception 'interest_closed' using errcode = '42501'; end if;

  select p.* into me from public.profiles p
  where p.owner_id = auth.uid() and p.consented_at is not null
    and not p.is_hidden and not p.matching_paused
  for no key update;
  if me.id is null or p_target is null or me.id = p_target then
    raise exception 'profile_required' using errcode = '42501';
  end if;

  -- 保留分段換行；只清走其他控制字元同多餘空行
  v_body := replace(replace(coalesce(p_body, ''), E'\r\n', E'\n'), E'\r', E'\n');
  v_body := regexp_replace(v_body, E'[\\x01-\\x08\\x0B\\x0C\\x0E-\\x1F\\x7F]', '', 'g');
  v_body := trim(regexp_replace(v_body, E'\n{4,}', E'\n\n\n', 'g'));
  if char_length(v_body) < 1 or char_length(v_body) > 1000 or v_body !~ '[^[:space:]]' then
    raise exception 'invalid_note_length' using errcode = '22023';
  end if;

  if exists (
    select 1 from public.profile_blocks blk
    where (blk.blocker_profile = me.id and blk.blocked_profile = p_target)
       or (blk.blocker_profile = p_target and blk.blocked_profile = me.id)
  ) then
    raise exception 'candidate_unavailable' using errcode = '42501';
  end if;

  -- 雙方互選＝自由對話（傾到啱先決定開唔開放帳戶）；只計今屆（round starts_at 之後）嘅互選
  select exists (
    select 1 from public.match_interests a
    join public.match_interests b
      on b.from_profile = a.to_profile and b.to_profile = a.from_profile
    where a.from_profile = me.id and a.to_profile = p_target
      and greatest(a.created_at, b.created_at) >= v_round.starts_at
  ) into v_mutual;

  -- v200：每日配對（preheat）連結嘅雙方，無論節日互選截咗未，都可以繼續匿名紙仔（節日截止唔封每日配對）
  select exists (
    select 1 from public.round_preheat_opens po
    where po.round_key = v_round.round_key
      and ((po.profile_id = me.id and po.match_profile_id = p_target)
        or (po.profile_id = p_target and po.match_profile_id = me.id))
  ) into v_preheat;

  -- 活動結束（mutual_closes_at）後：已互選／每日配對連結仍可繼續匿名對話；其他未互選就截止
  if now() >= v_round.mutual_closes_at and not v_mutual and not v_preheat then
    raise exception 'interest_closed' using errcode = '42501';
  end if;

  -- 只可以傳俾自己盲盒入面嘅對象、今屆互選咗嘅對象，或者今屆對方曾經傳過紙仔俾我
  select exists (
    select 1 from public.round_boxes b
    where b.round_key = v_round.round_key and b.profile_id = me.id and p_target = any(b.slots)
  ) into v_exposed;

  if not v_exposed and not v_mutual
     and not exists (
       select 1 from public.round_preheat_opens po
       where po.round_key = v_round.round_key
         and ((po.profile_id = me.id and po.match_profile_id = p_target)
           or (po.profile_id = p_target and po.match_profile_id = me.id))
     )
     and not exists (
    select 1 from public.blind_box_notes
    where sender_profile = p_target and recipient_profile = me.id
      and created_at >= v_round.starts_at
  ) then
    raise exception 'candidate_unavailable' using errcode = '42501';
  end if;

  -- P0：雙方確認開放帳戶前，匿名對話一律攔截聯絡資料（IG handle／電話含中文數字／WhatsApp／Telegram／連結）
  v_both_open := v_mutual
    and exists (select 1 from public.round_open_consents c1 where c1.round_key = v_round.round_key and c1.profile_id = me.id and c1.target_profile = p_target)
    and exists (select 1 from public.round_open_consents c2 where c2.round_key = v_round.round_key and c2.profile_id = p_target and c2.target_profile = me.id);
  if not v_both_open and public.contains_contact_info(v_body) then
    raise exception 'contact_blocked' using errcode = '22023';
  end if;

  select count(*) into v_sent_to_target
  from public.blind_box_notes
  where sender_profile = me.id and recipient_profile = p_target;

  v_pair_cap := case when v_mutual and now() >= v_round.mutual_closes_at then 2147483647 when v_mutual then 300 else 30 end;
  if v_sent_to_target >= v_pair_cap then
    raise exception 'note_pair_limit_reached' using errcode = '42501';
  end if;

  if not v_mutual then
    select exists (
      select 1 from public.blind_box_notes
      where sender_profile = p_target and recipient_profile = me.id
    ) into v_replied;

    if v_sent_to_target >= 3 and not v_replied then
      raise exception 'wait_for_reply' using errcode = '42501';
    end if;
  end if;

  select count(*) into v_sent_24h
  from public.blind_box_notes
  where sender_profile = me.id and created_at > now() - interval '24 hours';

  v_daily_cap := case when v_mutual and now() >= v_round.mutual_closes_at then 2147483647 when v_mutual then 300 else 100 end;
  if v_sent_24h >= v_daily_cap then
    raise exception 'note_limit_reached' using errcode = '42501';
  end if;

  insert into public.blind_box_notes (sender_profile, recipient_profile, body)
  values (me.id, p_target, v_body)
  returning id, created_at into v_note_id, v_created_at;

  return jsonb_build_object('ok', true, 'id', v_note_id, 'body', v_body, 'created_at', v_created_at, 'mutual', v_mutual);
end;
$$;

revoke all on function public.round_block_or_report(uuid, text, boolean, text, text) from public, anon, authenticated;
grant execute on function public.round_block_or_report(uuid, text, boolean, text, text) to authenticated;
revoke all on function public.round_send_note(uuid, text, text) from public, anon, authenticated;
grant execute on function public.round_send_note(uuid, text, text) to authenticated;

notify pgrst, 'reload schema';
