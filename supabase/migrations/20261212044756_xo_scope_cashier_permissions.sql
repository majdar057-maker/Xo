begin;
set local lock_timeout = '5s';

-- Keep an internal rollback snapshot and stop if a shift was opened after
-- the rollout preflight. The lock prevents a save racing this check.
lock table public.xo_state in access exclusive mode;
do $$
begin
 if exists(select 1 from public.xo_state s where id='main' and
   (jsonb_typeof(s.payload->'shift')='object' or exists
     (select 1 from jsonb_array_elements(s.payload->'tables') t where jsonb_typeof(t->'session')='object')))
 then raise exception 'An XO shift or station is open; postpone rollout'; end if;
 if exists(select 1 from pg_publication_namespace pn join pg_publication p on p.oid=pn.pnpubid
   join pg_namespace n on n.oid=pn.pnnspid where p.pubname='supabase_realtime' and n.nspname='public')
 then raise exception 'Public-schema-wide Realtime must be narrowed before rollout'; end if;
end $$;
create table xo_private.cashier_rollout_snapshot as
 select id, payload, revision, updated_at from public.xo_state where id='main';
alter table xo_private.cashier_rollout_snapshot enable row level security;
revoke all on xo_private.cashier_rollout_snapshot from public, anon, authenticated;

-- Paired with the UI patch. Deploy between shifts, after backing up and
-- draining unsynced work. Nothing is deleted from the underlying history.
alter table public.xo_state add column cashier_sales_from integer not null default 0
  check (cashier_sales_from >= 0);
update public.xo_state set cashier_sales_from = jsonb_array_length(payload->'sales');
revoke select on public.xo_state from public, anon, authenticated;
revoke insert, update, delete, truncate on public.xo_state from public, anon, authenticated;
revoke select (id,payload,revision,updated_at,cashier_sales_from),
       insert (id,payload,revision,updated_at,cashier_sales_from),
       update (id,payload,revision,updated_at,cashier_sales_from)
 on public.xo_state from public, anon, authenticated;

-- Broadcast only a revision number, never the cashier state or sales.
create table public.xo_state_signal (
 id text primary key check (id = 'main'), revision bigint not null
);
alter table public.xo_state_signal enable row level security;
revoke all on public.xo_state_signal from public, anon, authenticated;
grant select on public.xo_state_signal to authenticated;
create policy xo_signal_members on public.xo_state_signal for select to authenticated
 using ((select xo_private.session_live()) and exists
   (select 1 from public.xo_members m where m.user_id=(select auth.uid())));
insert into public.xo_state_signal select id, revision from public.xo_state where id='main';
do $$
begin
 if exists (select 1 from pg_publication where pubname='supabase_realtime' and puballtables) then
   raise exception 'Restrict Supabase Realtime publication to named tables before rollout';
 end if;
 if exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='xo_state') then
   execute 'alter publication supabase_realtime drop table public.xo_state';
 end if;
 if exists (select 1 from pg_publication where pubname='supabase_realtime') then
   execute 'alter publication supabase_realtime add table public.xo_state_signal';
 end if;
end $$;

create function xo_private.cashier_role() returns text
language sql stable set search_path = '' as $$
 select m.role from public.xo_members m
 where m.user_id=auth.uid() and m.role in ('employee','supervisor') and xo_private.session_live();
$$;
revoke all on function xo_private.cashier_role() from public, anon, authenticated;

create policy xo_supervisor_imports on public.xo_imports as restrictive
 for all to authenticated
 using ((select xo_private.session_live()) and exists
    (select 1 from public.xo_members m where m.user_id=(select auth.uid()) and m.role='supervisor'))
 with check ((select xo_private.session_live()) and exists
    (select 1 from public.xo_members m where m.user_id=(select auth.uid()) and m.role='supervisor'));

create function xo_private.active_sales(s jsonb, first_index integer) returns jsonb
language sql immutable set search_path = '' as $$
 select coalesce(jsonb_agg(a.item order by a.n),'[]'::jsonb)
 from jsonb_array_elements(s->'sales') with ordinality as a(item,n)
 where jsonb_typeof(s->'shift')='object' and a.n>first_index;
$$;
revoke all on function xo_private.active_sales(jsonb,integer) from public, anon, authenticated;

create function public.xo_read() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare access_role text := xo_private.cashier_role(); s public.xo_state%rowtype;
begin
 if access_role is null then raise exception 'XO membership required' using errcode='42501'; end if;
 select * into s from public.xo_state where id='main';
 if not found then return null; end if;
 if access_role='supervisor' then
   return jsonb_build_object('revision',s.revision,'payload',s.payload);
 end if;
 return jsonb_build_object('revision',s.revision,'payload',jsonb_build_object(
   'rates',s.payload->'rates','dur',s.payload->'dur','tables',s.payload->'tables',
   'products',s.payload->'products','events',s.payload->'events','categories',
   coalesce(s.payload->'categories','null'::jsonb),'shift',s.payload->'shift',
   'sales',xo_private.active_sales(s.payload,s.cashier_sales_from),'shifts','[]'::jsonb));
end $$;
revoke all on function public.xo_read() from public, anon, authenticated;
grant execute on function public.xo_read() to authenticated;

create function xo_private.only_change(a jsonb,b jsonb, allowed text[]) returns boolean
language sql immutable set search_path = '' as $$
 select jsonb_array_length(a)=jsonb_array_length(b) and not exists (
   select 1 from jsonb_array_elements(a) with ordinality x(item,n)
   join jsonb_array_elements(b) with ordinality y(item,n) using(n)
   where (x.item - allowed) is distinct from (y.item - allowed));
$$;
revoke all on function xo_private.only_change(jsonb,jsonb,text[]) from public, anon, authenticated;

create or replace function public.xo_save(expected bigint, next_payload jsonb)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
 access_role text := xo_private.cashier_role(); s public.xo_state%rowtype;
 before_shift jsonb; after_shift jsonb; safe_payload jsonb;
 existing jsonb; incoming jsonb; additions jsonb; closed jsonb;
 old_count integer; boundary integer; end_ms numeric;
 server_ms numeric := floor(extract(epoch from clock_timestamp())*1000);
begin
 if access_role is null then raise exception 'XO membership required' using errcode='42501'; end if;
 if expected is null or expected < -1 or jsonb_typeof(next_payload) is distinct from 'object' or exists (
   select 1 from unnest(array['tables','dur','products','events','sales','shifts']) as f(k)
   where jsonb_typeof(next_payload->f.k) is distinct from 'array'
 ) or jsonb_typeof(next_payload->'rates') is distinct from 'object'
   or coalesce(jsonb_typeof(next_payload->'shift'),'missing') not in ('object','null') then
   raise exception 'Invalid XO data' using errcode='22023';
 end if;
 select * into s from public.xo_state where id='main' for update;
 if not found then
   if access_role<>'supervisor' then raise exception 'XO supervisor required' using errcode='42501'; end if;
   if expected<>-1 then return false; end if;
   insert into public.xo_state(id,payload,revision,cashier_sales_from)
     values('main',next_payload,0,jsonb_array_length(next_payload->'sales')) on conflict(id) do nothing;
   if not found then return false; end if;
   insert into public.xo_state_signal values ('main',0)
     on conflict(id) do update set revision=excluded.revision;
   return true;
 end if;
 if s.revision<>expected then return false; end if;
 before_shift := s.payload->'shift'; after_shift := next_payload->'shift';
 old_count := jsonb_array_length(s.payload->'sales'); boundary := s.cashier_sales_from;
 if access_role='supervisor' then
   safe_payload := next_payload;
   -- Supervisor corrections or restores may change the array. Hide the
   -- rebuilt historical data from cashiers rather than guessing its scope.
   if before_shift is distinct from after_shift or not (
      (next_payload->'sales') @> (s.payload->'sales'))
      or exists(select 1 from jsonb_array_elements(s.payload->'sales') with ordinality x(item,n)
                where x.item is distinct from (next_payload->'sales')->((x.n-1)::int))
   then boundary := jsonb_array_length(next_payload->'sales'); end if;
 else
   if (next_payload->'rates') is distinct from (s.payload->'rates')
      or (next_payload->'dur') is distinct from (s.payload->'dur')
      or (s.payload ? 'categories' and (next_payload->'categories') is distinct from (s.payload->'categories'))
      or not xo_private.only_change(s.payload->'tables',next_payload->'tables',array['status','session'])
      or not xo_private.only_change(s.payload->'products',next_payload->'products',array['qty'])
      or not xo_private.only_change(s.payload->'events',next_payload->'events',array['sold']) then
     raise exception 'XO supervisor required for settings' using errcode='42501';
   end if;
   if exists(select 1 from jsonb_array_elements(next_payload->'products') p where
     case when jsonb_typeof(p->'qty')='number' then (p->>'qty')::numeric < 0
      or (p->>'qty')::numeric <> floor((p->>'qty')::numeric) else true end)
    or exists(select 1 from jsonb_array_elements(next_payload->'events') e where
     case when jsonb_typeof(e->'sold')='number' and jsonb_typeof(e->'cap')='number'
      then (e->>'sold')::numeric<0 or (e->>'sold')::numeric>(e->>'cap')::numeric
        or (e->>'sold')::numeric<>floor((e->>'sold')::numeric) else true end)
   then raise exception 'Invalid inventory count' using errcode='22023'; end if;
   existing := xo_private.active_sales(s.payload,boundary);
   incoming := next_payload->'sales'; closed := s.payload->'shifts';
   if jsonb_array_length(incoming)<jsonb_array_length(existing)
     or exists(select 1 from jsonb_array_elements(existing) with ordinality x(item,n)
               where x.item is distinct from incoming->((x.n-1)::int)) then
     raise exception 'XO sales history is read-only' using errcode='42501';
   end if;
   select coalesce(jsonb_agg(item order by n),'[]'::jsonb) into additions
   from jsonb_array_elements(incoming) with ordinality a(item,n)
   where n>jsonb_array_length(existing);
   if before_shift='null'::jsonb and jsonb_typeof(after_shift)='object' then
     if jsonb_typeof(after_shift->'start') is distinct from 'number'
       or coalesce(after_shift->>'type','') not in ('صباحية','مسائية')
       or coalesce(length(btrim(after_shift->>'name')),0) not between 1 and 100
       or after_shift - array['name','type','start'] <> '{}'::jsonb
       or abs((after_shift->>'start')::numeric-server_ms)>900000 then
       raise exception 'Invalid opening shift' using errcode='22023';
     end if;
     boundary:=old_count;
   elsif jsonb_typeof(before_shift)='object' and after_shift='null'::jsonb then
     if exists(select 1 from jsonb_array_elements(next_payload->'tables') t where jsonb_typeof(t->'session')='object')
        or exists(select 1 from jsonb_array_elements(s.payload->'tables') t where jsonb_typeof(t->'session')='object')
     then raise exception 'End active sessions before closing the shift' using errcode='22023'; end if;
     end_ms := greatest(server_ms,(before_shift->>'start')::numeric);
     closed := closed || jsonb_build_array(before_shift || jsonb_build_object('end',end_ms));
     boundary:=old_count;
   elsif before_shift is distinct from after_shift then
     raise exception 'XO shift cannot be replaced' using errcode='42501';
   end if;
   if next_payload->'shifts'<>'[]'::jsonb then
     -- Existing client sends its just-closed shift; the server authors the
     -- recorded end time instead. No other history input is accepted.
     if not (jsonb_typeof(before_shift)='object' and after_shift='null'::jsonb
       and jsonb_array_length(next_payload->'shifts')=1
       and ((next_payload->'shifts'->0)-'end')=before_shift) then
       raise exception 'XO shift history is read-only' using errcode='42501';
     end if;
   end if;
   if jsonb_array_length(additions)>0 then
     if before_shift is distinct from after_shift or jsonb_typeof(before_shift)<>'object'
       or exists(select 1 from jsonb_array_elements(additions) e where
          jsonb_typeof(e) is distinct from 'object'
          or coalesce(length(e->>'id'),0) not between 1 and 120
          or coalesce(e->>'kind','') not in ('لعب','سناك','تذاكر')
          or e->>'employee' is distinct from before_shift->>'name'
          or e->>'shift' is distinct from before_shift->>'type'
          or case when jsonb_typeof(e->'time')='number' and jsonb_typeof(e->'total')='number'
                  then (e->>'time')::numeric < (before_shift->>'start')::numeric
                    or (e->>'time')::numeric>server_ms+900000 or (e->>'total')::numeric<0 else true end)
       or exists(select 1 from jsonb_array_elements(additions) e join jsonb_array_elements(s.payload->'sales') o on e->>'id'=o->>'id')
       or exists(select 1 from jsonb_array_elements(additions) e group by e->>'id' having count(*)>1)
     then raise exception 'Invalid checkout data' using errcode='22023'; end if;
   end if;
   safe_payload:= s.payload || jsonb_build_object('tables',next_payload->'tables','products',next_payload->'products',
      'events',next_payload->'events','shift',after_shift,'sales',(s.payload->'sales') || additions,'shifts',closed);
 end if;
 update public.xo_state set payload=safe_payload, revision=s.revision+1, updated_at=now(),
   cashier_sales_from=boundary where id='main';
 insert into public.xo_state_signal values('main',s.revision+1)
   on conflict(id) do update set revision=excluded.revision;
 return true;
end $$;
revoke all on function public.xo_save(bigint,jsonb) from public, anon, authenticated;
grant execute on function public.xo_save(bigint,jsonb) to authenticated;
notify pgrst, 'reload schema';
commit;
