-- Preserve eligibility for existing Google signups and record all future new accounts.
create or replace function public.require_google_signup()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
begin
  insert into public.google_signup_eligibility (user_id) values (new.id);
  return new;
end;
$$;

create or replace function public.claim_welcome_credits(p_user_id uuid)
returns integer
language plpgsql
security definer set search_path = ''
as $$
declare
  inserted_id uuid;
  granted integer := 20;
  user_email text;
  candidate text;
begin
  if p_user_id is null then
    return 0;
  end if;

  if not exists (select 1 from public.google_signup_eligibility where user_id = p_user_id) then
    return 0;
  end if;

  -- 第二道闸门：黑名单命中就不发。必须在写 credit_grants 之前返回。
  select lower(btrim(u.email)) into user_email
  from auth.users u
  where u.id = p_user_id;

  if user_email is not null and position('@' in user_email) > 0 then
    candidate := split_part(user_email, '@', 2);

    while position('.' in candidate) > 0 loop
      if exists (
        select 1
        from public.blocked_email_domains b
        where b.domain = candidate
          and b.active
      ) then
        return 0;
      end if;

      candidate := substring(candidate from position('.' in candidate) + 1);
    end loop;
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('welcome:' || p_user_id::text, 0)
  );

  insert into public.credit_grants (user_id, source, amount, idempotency_key)
  values (p_user_id, 'welcome', granted, 'welcome:' || p_user_id::text)
  on conflict (idempotency_key) do nothing
  returning id into inserted_id;

  if inserted_id is null then
    return 0;
  end if;

  perform public.ensure_permanent_bucket(p_user_id);

  update public.entitlement_periods
  set credits_granted = credits_granted + granted
  where user_id = p_user_id
    and bucket = 'permanent';

  return granted;
end;
$$;


revoke execute on function public.claim_welcome_credits(uuid) from public, anon, authenticated;
grant execute on function public.claim_welcome_credits(uuid) to service_role;
comment on function public.claim_welcome_credits(uuid) is 'One-time 20 credits for eligible new accounts; existing grants are unchanged.';
