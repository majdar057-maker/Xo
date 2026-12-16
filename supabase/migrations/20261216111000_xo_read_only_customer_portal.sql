-- Additive read-only XO customer projection. No private state is granted.
create or replace function xo_private.portal_match_time(raw text) returns timestamptz language plpgsql stable set search_path='' as $$
begin
 if raw is null or length(raw)>45 or raw !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}(:[0-9]{2}([.][0-9]{1,6})?)?(Z|[+-][0-9]{2}(:?[0-9]{2})?)?$' then return null; end if;
 if raw ~ '(Z|[+-][0-9]{2}(:?[0-9]{2})?)$' then return raw::timestamptz; end if;
 return raw::timestamp at time zone 'Asia/Damascus';
exception when invalid_datetime_format or datetime_field_overflow or invalid_time_zone_displacement_value then return null;
end $$;
revoke all on function xo_private.portal_match_time(text) from public, anon, authenticated;
create or replace function public.xo_customer_portal() returns jsonb language sql stable security definer set search_path='' as $$
 with state as (select coalesce((select payload from public.xo_state where id='main'),'{}'::jsonb) d),
 tables as (select t, n from state cross join lateral jsonb_array_elements(case when jsonb_typeof(d->'tables')='array' then d->'tables' else '[]'::jsonb end) with ordinality as x(t,n) where t->>'type' in ('PS4','PS5','CAFE') and t->>'n' ~ '^[1-9][0-9]{0,5}$' and coalesce(t->>'status','')<>'صيانة' order by n limit 250),
 snacks as (select p,n from state cross join lateral jsonb_array_elements(case when jsonb_typeof(d->'products')='array' then d->'products' else '[]'::jsonb end) with ordinality as x(p,n) where nullif(btrim(p->>'name'),'') is not null and p->>'price' ~ '^[0-9]{1,10}([.][0-9]{1,2})?$' order by n limit 500),
 matches as (select e,xo_private.portal_match_time(e->>'time') at from state cross join lateral jsonb_array_elements(case when jsonb_typeof(d->'events')='array' then d->'events' else '[]'::jsonb end) as x(e) where nullif(btrim(e->>'name'),'') is not null and e->'publicListed'='true'::jsonb),
 upcoming as (select e,at from matches where at>=now()-interval '4 hours' order by at limit 100)
 select jsonb_build_object('serverTime',now(),
 'tables',coalesce((select jsonb_agg(jsonb_build_object('id',(t->>'type')||'-'||(t->>'n'),'label','طاولة '||(t->>'n'),'console',t->>'type',
 'status',case when jsonb_typeof(t->'session')='object' or t->>'status'='مشغولة' then 'occupied' when t->>'status'='محجوزة' then 'reserved' else 'vacant' end,
 'startedAt',case when t->'session'->>'start' ~ '^[0-9]{12,13}$' then to_timestamp((t->'session'->>'start')::double precision/1000) end,
 'endsAt',case when t->'session'->>'end' ~ '^[0-9]{12,13}$' then to_timestamp((t->'session'->>'end')::double precision/1000) end) order by n) from tables),'[]'::jsonb),
 'snacks',coalesce((select jsonb_agg(jsonb_build_object('id',left(p->>'id',80),'name',left(p->>'name',120),'category',left(coalesce(nullif(p->>'category',''),'أخرى'),60),'price',(p->>'price')::numeric) order by n) from snacks),'[]'::jsonb),
 'matches',coalesce((select jsonb_agg(jsonb_build_object('id',left(e->>'id',80),'title',left(e->>'name',140),'description',left(e->>'description',900),'league',left(e->>'league',100),'startsAt',at,
 'imageUrl',case when length(e->>'imageUrl')<=1000 and e->>'imageUrl' ~ '^https://[a-zA-Z0-9][^[:space:]]+$' then e->>'imageUrl' end,
 'price',case when e->>'price' ~ '^[0-9]{1,10}([.][0-9]{1,2})?$' then (e->>'price')::numeric end,
 'ticketsAvailable',case when e->>'cap' ~ '^[0-9]{1,8}$' and e->>'sold' ~ '^[0-9]{1,8}$' then (e->>'cap')::int > (e->>'sold')::int else false end) order by at) from upcoming),'[]'::jsonb))
$$;
revoke all on function public.xo_customer_portal() from public, anon, authenticated;
grant execute on function public.xo_customer_portal() to anon, authenticated;

-- Posters are expressly public. Only a signed-in XO supervisor can upload files.
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values ('xo-match-posters','xo-match-posters',true,2097152,array['image/jpeg','image/png','image/webp'])
on conflict(id) do nothing;
create policy xo_match_posters_insert on storage.objects for insert to authenticated
with check (bucket_id='xo-match-posters' and name ~ '^matches/[A-Za-z0-9._-]{12,95}[.](jpg|jpeg|png|webp)$'
 and (select xo_private.session_live())
 and exists(select 1 from public.xo_members m where m.user_id=(select auth.uid()) and m.role='supervisor'));
