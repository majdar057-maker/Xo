-- Keep the existing roster; only edit named credentials. No account data is mutated.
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
  if action is distinct from 'update' then
    raise exception 'XO account roster is fixed' using errcode='42501';
  end if;
  if new_name is null or new_name !~ '^[A-Za-z0-9][A-Za-z0-9._-]{2,31}$' then
    raise exception 'Invalid username' using errcode='22023';
  end if;
  if new_password is not null and (char_length(new_password)<12 or octet_length(new_password)>72) then
    raise exception 'Invalid password length' using errcode='22023';
  end if;
  select * into account from public.xo_account_registry where user_id=target for update;
  if not found then raise exception 'Account missing' using errcode='22023'; end if;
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
  delete from auth.sessions where user_id=target;
  return 'true';
end;
$$;
revoke all on function public.xo_accounts(text,uuid,text,text) from public, anon;
grant execute on function public.xo_accounts(text,uuid,text,text) to authenticated;
