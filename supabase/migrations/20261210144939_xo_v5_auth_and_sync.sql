begin;
create schema if not exists xo_private;
revoke all on schema xo_private from public, anon, authenticated;
grant usage on schema xo_private to authenticated;

create or replace function xo_private.session_live() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from auth.sessions
    where id::text = (auth.jwt()->>'session_id') and user_id = auth.uid()
  );
$$;
revoke all on function xo_private.session_live() from public, anon;
grant execute on function xo_private.session_live() to authenticated;

create policy xo_member_live_session on public.xo_members as restrictive
for select to authenticated using ((select xo_private.session_live()));
revoke all on public.xo_members, public.xo_state, public.xo_account_registry, public.xo_imports from public, anon, authenticated;
grant select on public.xo_members, public.xo_state to authenticated;
grant select,insert on public.xo_imports to authenticated;

create or replace function public.xo_save(expected bigint, next_payload jsonb)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  if not xo_private.session_live() or not exists
    (select 1 from public.xo_members where user_id=auth.uid()) then
    raise exception 'XO membership required' using errcode='42501';
  end if;
  if jsonb_typeof(next_payload) is distinct from 'object' or exists (
    select 1 from unnest(array['tables','dur','products','events','sales','shifts']) as fields(field)
    where jsonb_typeof(next_payload->field) is distinct from 'array'
  ) or jsonb_typeof(next_payload->'rates') is distinct from 'object'
    or coalesce(jsonb_typeof(next_payload->'shift'),'missing') not in ('object','null') then
    raise exception 'Invalid XO data' using errcode='22023';
  end if;
  if expected = -1 then
    insert into public.xo_state(id,payload,revision) values ('main',next_payload,0)
    on conflict (id) do nothing;
  else
    update public.xo_state set payload=next_payload,revision=revision+1,updated_at=now()
    where id='main' and revision=expected;
  end if;
  return found;
end;
$$;
revoke all on function public.xo_save(bigint,jsonb) from public, anon;
grant execute on function public.xo_save(bigint,jsonb) to authenticated;

create unique index xo_username_ci on public.xo_account_registry(lower(username));

create or replace function xo_private.provision(account_name text, pass_hash text, account_role text)
returns uuid language plpgsql set search_path = '' as $$
declare
  account_id uuid := gen_random_uuid();
  login_email text := lower(account_name)||'@users.xo-gaming.invalid';
begin
  insert into auth.users(instance_id,id,aud,role,email,encrypted_password,email_confirmed_at,
    raw_app_meta_data,raw_user_meta_data,created_at,updated_at,
    confirmation_token,recovery_token,email_change_token_new,email_change)
  values ('00000000-0000-0000-0000-000000000000',account_id,'authenticated','authenticated',
    login_email,pass_hash,now(),'{"provider":"email","providers":["email"]}'::jsonb,
    '{}'::jsonb,now(),now(),'','','','');
  insert into auth.identities(provider_id,user_id,identity_data,provider,created_at,updated_at)
  values (account_id::text,account_id,jsonb_build_object('sub',account_id,'email',login_email,'email_verified',true),'email',now(),now());
  insert into public.xo_members values (account_id,account_role,account_name);
  insert into public.xo_account_registry(username,role,user_id) values (account_name,account_role,account_id)
  on conflict (username) do update set user_id=excluded.user_id
  where xo_account_registry.user_id is null and xo_account_registry.role=excluded.role;
  if not found then raise exception 'Username already exists' using errcode='23505'; end if;
  return account_id;
end;
$$;
revoke all on function xo_private.provision(text,text,text) from public, anon, authenticated;

create or replace function xo_private.guard_credentials() returns trigger
language plpgsql set search_path = '' as $$
begin
  if current_user <> 'postgres'
    and (new.encrypted_password is distinct from old.encrypted_password
      or new.email is distinct from old.email
      or new.phone is distinct from old.phone
      or new.email_change is distinct from old.email_change)
    and (old.raw_app_meta_data->>'xo_managed'='true' or old.email like '%@users.xo-gaming.invalid') then
    raise exception 'XO credentials are managed by the supervisor' using errcode='42501';
  end if;
  return new;
end;
$$;
revoke all on function xo_private.guard_credentials() from public, anon, authenticated;
create trigger xo_guard_credentials before update of encrypted_password,email,phone,email_change on auth.users
for each row execute function xo_private.guard_credentials();

create or replace function public.xo_accounts(action text, target uuid default null, new_name text default null, new_password text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  account public.xo_account_registry%rowtype;
  login_email text;
begin
  if not xo_private.session_live() or not exists
    (select 1 from public.xo_members where user_id=auth.uid() and role='supervisor') then
    raise exception 'XO supervisor required' using errcode='42501';
  end if;
  if action='list' then
    return (select coalesce(jsonb_agg(jsonb_build_object('id',user_id,'username',username,'role',role)
      order by role desc, lower(username)),'[]') from public.xo_account_registry where user_id is not null);
  end if;
  if action is null or action not in ('create','update','delete') then
    raise exception 'Invalid action' using errcode='22023';
  end if;
  if action <> 'delete' and (new_name is null or new_name !~ '^[A-Za-z0-9][A-Za-z0-9._-]{2,31}$') then
    raise exception 'Invalid username' using errcode='22023';
  end if;
  if action='create' and new_password is null or new_password is not null
      and (char_length(new_password)<12 or octet_length(new_password)>72) then
    raise exception 'Invalid password length' using errcode='22023';
  end if;
  if action='create' then
    perform xo_private.provision(new_name,extensions.crypt(new_password,extensions.gen_salt('bf',10)),'employee');
    return 'true';
  end if;
  select * into account from public.xo_account_registry where user_id=target for update;
  if not found then raise exception 'Account missing' using errcode='22023'; end if;
  if action='delete' then
    if account.role='supervisor' then raise exception 'Supervisor cannot be deleted' using errcode='42501'; end if;
    delete from public.xo_account_registry where user_id=target;
    delete from public.xo_members where user_id=target;
    update auth.users set email=target::text||'@deleted.xo-gaming.invalid', banned_until='infinity',
      encrypted_password=null, raw_app_meta_data=raw_app_meta_data||'{"xo_managed":true}'::jsonb where id=target;
    delete from auth.identities where user_id=target;
  else
    if account.username=new_name and new_password is null then return 'true'; end if;
    login_email := lower(new_name)||'@users.xo-gaming.invalid';
    update public.xo_account_registry set username=new_name where user_id=target;
    update public.xo_members set display_name=new_name where user_id=target;
    update auth.users set email=login_email,updated_at=now(),
      encrypted_password=case when new_password is null then encrypted_password
        else extensions.crypt(new_password,extensions.gen_salt('bf',10)) end
    where id=target;
    update auth.identities set identity_data=jsonb_set(identity_data,'{email}',to_jsonb(login_email)),updated_at=now()
    where user_id=target and provider='email';
  end if;
  delete from auth.sessions where user_id=target;
  return 'true';
end;
$$;
revoke all on function public.xo_accounts(text,uuid,text,text) from public, anon;
grant execute on function public.xo_accounts(text,uuid,text,text) to authenticated;
commit;
