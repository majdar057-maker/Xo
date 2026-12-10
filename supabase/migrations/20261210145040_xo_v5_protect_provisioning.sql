create or replace function xo_private.guard_credentials() returns trigger
language plpgsql set search_path = '' as $$
begin
  if current_user = 'postgres' then return new; end if;
  if tg_op = 'INSERT' then
    if lower(new.email) like '%@users.xo-gaming.invalid' then
      raise exception 'XO accounts are provisioned by the supervisor' using errcode='42501';
    end if;
  elsif (old.raw_app_meta_data->>'xo_managed'='true' or old.email like '%@users.xo-gaming.invalid'
       or lower(new.email) like '%@users.xo-gaming.invalid')
    and (new.encrypted_password is distinct from old.encrypted_password
      or new.email is distinct from old.email
      or new.phone is distinct from old.phone
      or new.email_change is distinct from old.email_change) then
    raise exception 'XO credentials are managed by the supervisor' using errcode='42501';
  end if;
  return new;
end;
$$;
drop trigger xo_guard_credentials on auth.users;
create trigger xo_guard_credentials before insert or update of encrypted_password,email,phone,email_change on auth.users
for each row execute function xo_private.guard_credentials();

create or replace function xo_private.guard_initial_state() returns trigger
language plpgsql set search_path = '' as $$
begin
  if auth.uid() is not null and not exists
    (select 1 from public.xo_members where user_id=auth.uid() and role='supervisor') then
    raise exception 'XO supervisor required to initialize' using errcode='42501';
  end if;
  return new;
end;
$$;
revoke all on function xo_private.guard_initial_state() from public, anon, authenticated;
create trigger xo_supervisor_initial_state before insert on public.xo_state
for each row execute function xo_private.guard_initial_state();
