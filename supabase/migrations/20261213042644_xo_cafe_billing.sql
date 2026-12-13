begin;
set local lock_timeout='5s';

-- Switch the billing contracts between shifts. Do not write live business data.
lock table public.xo_state in share row exclusive mode;
do $$
begin
 if exists(select 1 from public.xo_state s where id='main' and
   (jsonb_typeof(s.payload->'shift')='object' or exists
     (select 1 from jsonb_array_elements(s.payload->'tables') t where jsonb_typeof(t->'session')='object')))
 then raise exception 'An XO shift or station is open; postpone cafe rollout'; end if;
end $$;

create function xo_private.cafe_price(v jsonb) returns numeric
language sql immutable set search_path='' as $$
 select case when jsonb_typeof(v)='number' then case when (v#>>'{}')::numeric between 0 and 1000000000 then (v#>>'{}')::numeric end end;
$$;
revoke all on function xo_private.cafe_price(jsonb) from public,anon,authenticated;

create function xo_private.cafe_check_line(x jsonb, b jsonb) returns void
language plpgsql immutable set search_path='' as $$
declare p jsonb; q numeric; unit numeric; cost numeric; label text; service text:=x->>'service';
begin
 q:=xo_private.cafe_price(x->'qty');
 if q is null or q<1 or trunc(q)<>q then raise exception 'Invalid XO order quantity' using errcode='22023';end if;
 if service is not null then
  if service not in ('chair','hospitality') or q>250 then raise exception 'Invalid XO cafe service' using errcode='22023';end if;
  unit:=xo_private.cafe_price(b->'rates'->('service-'||service));
  if service='hospitality' then unit:=coalesce(unit,0);end if;
  cost:=0;label:=case service when 'chair' then 'كرسي إضافي' else 'ضيافة' end;
 else
  select item into p from jsonb_array_elements(b->'products') item where item->>'id'=x->>'productId';
  unit:=xo_private.cafe_price(p->'price');cost:=xo_private.cafe_price(p->'cost'); label:=p->>'name';
  if q>coalesce(xo_private.cafe_price(p->'qty'),0) then raise exception 'XO quantity exceeds stock' using errcode='22023';end if;
 end if;
 if unit is null or cost is null or coalesce(x->>'name',x->>'details') is distinct from label
    or jsonb_typeof(x->'total') is distinct from 'number' or (x->>'total')::numeric<>unit*q
    or jsonb_typeof(x->'cost') is distinct from 'number' or (x->>'cost')::numeric<>cost*q then
  raise exception 'XO order price does not match the catalog' using errcode='42501';
 end if;
end $$;
revoke all on function xo_private.cafe_check_line(jsonb,jsonb) from public,anon,authenticated;

create function xo_private.cafe_guard(b jsonb, a jsonb, role_name text, now_ms numeric) returns void
language plpgsql set search_path='' as $$
declare
 c jsonb; t jsonb; s jsonb; o jsonb; k jsonb; x jsonb; y jsonb; receipt jsonb; lines jsonb;
 mode text; plan text; s_id text; prefix text; pick text; prior_device text;
 cust_id text; label text; expected_mode text;
 unit_price numeric; hours numeric; n numeric; duration numeric; old_ms numeric;
 s_total numeric; t_end numeric; t_start numeric; expected_bill numeric; sale_ms numeric;
 current_hours numeric; oldn integer; taken numeric;
begin
 if role_name='supervisor' then
  if a->'rates'->'__customers' is distinct from b->'rates'->'__customers'
    and (a->'rates' ? '__customers') then
   if jsonb_typeof(a->'rates'->'__customers') is distinct from 'array' then raise exception 'Invalid XO customer list' using errcode='22023';end if;
   if jsonb_array_length(a->'rates'->'__customers')>100 or exists(
    select 1 from jsonb_array_elements(a->'rates'->'__customers') z
    where jsonb_typeof(z) is distinct from 'object' or length(coalesce(z->>'id','')) not between 1 and 120
      or length(btrim(coalesce(z->>'name',''))) not between 1 and 60
      or (z->'hour' is distinct from 'null'::jsonb and xo_private.cafe_price(z->'hour') is null)
      or (z->'match' is distinct from 'null'::jsonb and xo_private.cafe_price(z->'match') is null)
      or (xo_private.cafe_price(z->'hour') is null and xo_private.cafe_price(z->'match') is null)
     ) or exists(select 1 from jsonb_array_elements(a->'rates'->'__customers') z group by z->>'id' having count(*)>1)
       or exists(select 1 from jsonb_array_elements(a->'rates'->'__customers') z group by lower(btrim(z->>'name')) having count(*)>1)
   then raise exception 'Invalid XO special price' using errcode='22023';end if;
  end if;
  return;
 end if;
 if b->'rates' is distinct from a->'rates' then raise exception 'XO supervisor required for prices' using errcode='42501';end if;
 if exists(select 1 from jsonb_array_elements(a->'tables') zt
   where zt->'session'->>'id' is not null group by zt->'session'->>'id' having count(*)>1) then
  raise exception 'Duplicate XO session' using errcode='22023';
 end if;
 for t in select value from jsonb_array_elements(a->'tables') loop
  s:=t->'session'; if s is null or s='null'::jsonb then continue;end if;
  if jsonb_typeof(s) is distinct from 'object' then raise exception 'Invalid XO session' using errcode='22023';end if;
  s_id:=s->>'id'; k:=s->'billing';
  if k is null then
   -- Deploy a new client without breaking an already open legacy session.
   if s_id is not null or not exists(select 1 from jsonb_array_elements(b->'tables') bt
     where jsonb_typeof(bt->'session')='object' and not (bt->'session' ? 'billing')
       and bt->'session'->'start'=s->'start') then
    raise exception 'Reload XO before starting a new session' using errcode='22023';
   end if;
   continue;
  end if;
  if length(coalesce(s_id,'')) not between 1 and 120
   or jsonb_typeof(k) is distinct from 'object' or jsonb_typeof(s->'snacks') is distinct from 'array'
   or k->>'device' is distinct from t->>'type' or t->>'type' not in ('CAFE','PS4','PS5')
   or s->>'players' not in ('2','3','4') or (t->>'type'='CAFE' and s->>'players'<>'2')
   or jsonb_typeof(s->'start') is distinct from 'number'
   or (s->'end' is distinct from 'null'::jsonb and jsonb_typeof(s->'end') is distinct from 'number')
   or jsonb_typeof(b->'shift') is distinct from 'object'
   or s->>'shift' is distinct from b->'shift'->>'type' or s->>'employee' is distinct from b->'shift'->>'name'
   or xo_private.cafe_price(s->'paid') is null then raise exception 'Invalid XO session fields' using errcode='22023';
  end if;
  select bt->'session' into o from jsonb_array_elements(b->'tables') bt where bt->'session'->>'id'=s_id;
  mode:=k->>'mode';plan:=k->>'plan';pick:=k->>'selection';
  hours:=xo_private.cafe_price(k->'hourly');unit_price:=xo_private.cafe_price(k->'unit');
  duration:=xo_private.cafe_price(k->'baseMinutes');t_start:=(s->>'start')::numeric;t_end:=(s->>'end')::numeric;
  s_total:=xo_private.cafe_price(s->'totalMs');
  if unit_price is null or xo_private.cafe_price(s->'rate') is distinct from unit_price
   or coalesce(mode,'') not in ('time','match') then
    raise exception 'Invalid XO billing' using errcode='22023';
  end if;
  if o is null then
   if abs(t_start-now_ms)>900000 then raise exception 'Invalid XO start time' using errcode='22023';end if;
   cust_id:=k->>'profile';label:=null;
   if cust_id is not null then
    select z into c from jsonb_array_elements(coalesce(b->'rates'->'__customers','[]'::jsonb)) z where z->>'id'=cust_id;
    if c is null then raise exception 'Unknown XO customer' using errcode='42501';end if;
    label:=c->>'name';
   else c:=null;end if;
   if s->>'customerLabel' is distinct from label then raise exception 'Invalid XO customer' using errcode='42501';end if;
   prefix:=(t->>'type')||'-'||(s->>'players')||'-';
   if mode='match' then
    expected_bill:=coalesce(xo_private.cafe_price(c->'match'),xo_private.cafe_price(b->'rates'->(prefix||'match')));
    if plan is distinct from 'match' or pick is distinct from 'match' or hours is not null or duration is not null or t_end is not null or s_total is not null then raise exception 'Invalid XO match plan' using errcode='22023';end if;
   else
    current_hours:=coalesce(xo_private.cafe_price(c->'hour'),xo_private.cafe_price(b->'rates'->(prefix||'open')));
    if hours is distinct from current_hours then raise exception 'XO hourly rate is set by the supervisor' using errcode='42501';end if;
    if pick='open' then
     if duration is not null or t_end is not null or s_total is not null then raise exception 'Invalid open XO session' using errcode='22023';end if;
    else
     if duration is null or duration not between 1 and 1440 or trunc(duration)<>duration
       or s_total is distinct from duration*60000 or t_end is distinct from t_start+s_total
       or (pick is distinct from 'custom' and (pick is distinct from (duration::integer)::text or not (b->'dur' @> jsonb_build_array(duration)))) then
      raise exception 'Invalid timed XO session' using errcode='22023';
     end if;
    end if;
    expected_bill:=case when (c->>'hour') is null and pick not in ('open','custom') then xo_private.cafe_price(b->'rates'->(prefix||pick)) end;
    expected_mode:=case when expected_bill is null then 'hour' else 'fixed' end;
    if plan is distinct from expected_mode then raise exception 'Invalid XO time plan' using errcode='42501';end if;
    expected_bill:=coalesce(expected_bill,current_hours);
   end if;
   if unit_price is distinct from expected_bill then raise exception 'XO price is set by the supervisor' using errcode='42501';end if;
  else
   if (s-array['end','totalMs','fixed','matches','snacks']) is distinct from (o-array['end','totalMs','fixed','matches','snacks']) then
    raise exception 'XO session rate and customer cannot be changed' using errcode='42501';
   end if;
   old_ms:=xo_private.cafe_price(o->'totalMs');
   if mode='time' and old_ms is not null then
    if s_total is null or s_total<old_ms or (s_total-old_ms)>86400000 or mod(s_total-old_ms,60000)<>0
      or (s_total=old_ms and s->'end' is distinct from o->'end')
      or (s_total>old_ms and (hours is null or t_end is null or t_end-(s_total-old_ms)<(o->>'end')::numeric or t_end-(s_total-old_ms)>greatest(now_ms+900000,(o->>'end')::numeric))) then
      raise exception 'Invalid XO extension' using errcode='22023';
    end if;
   elsif s->'end' is distinct from o->'end' or s->'totalMs' is distinct from o->'totalMs' then
    raise exception 'Invalid XO session duration' using errcode='22023';
   end if;
  end if;
  if mode='match' then
   n:=xo_private.cafe_price(s->'matches');
   if n is null or n not between 1 and 250 or trunc(n)<>n then raise exception 'Invalid XO match count' using errcode='22023';end if;
   expected_bill:=n*unit_price;
  elsif t_end is null then
   expected_bill:=null;
  else
   expected_bill:=case plan when 'fixed' then unit_price else unit_price*duration/60 end + coalesce(hours*(s_total/60000-duration)/60,0);
  end if;
  if (expected_bill is null and s->'fixed' is distinct from 'null'::jsonb)
   or (expected_bill is not null and (jsonb_typeof(s->'fixed') is distinct from 'number' or abs(expected_bill-(s->>'fixed')::numeric)>.001)) then
   raise exception 'XO bill does not match pricing' using errcode='42501';
  end if;
  oldn:=coalesce(jsonb_array_length(o->'snacks'),0);
  if jsonb_array_length(s->'snacks')<oldn or exists(select 1 from jsonb_array_elements(coalesce(o->'snacks','[]'::jsonb)) with ordinality z(i,j) where z.i is distinct from (s->'snacks')->((z.j-1)::int)) then
   raise exception 'XO table orders are append-only' using errcode='42501';
  end if;
  for x in select i from jsonb_array_elements(s->'snacks') with ordinality z(i,j) where j>oldn loop perform xo_private.cafe_check_line(x,b);end loop;
 end loop;

 -- Cashiers can add priced orders, but in inventory each decrement must
 -- correspond to a new order or sale. A completed table must have its receipt.
 for t in select value from jsonb_array_elements(b->'tables') loop
  o:=t->'session';s_id:=o->>'id';
  if not (o ? 'billing') or s_id is null or exists(select 1 from jsonb_array_elements(a->'tables') at where at->'session'->>'id'=s_id) then continue;end if;
  select item into receipt from jsonb_array_elements(a->'sales') item where item->>'sessionId'=s_id and item->>'kind'='لعب';
  if receipt is null or jsonb_typeof(receipt->'time') is distinct from 'number'
    or (select count(*) from jsonb_array_elements(a->'sales') item where item->>'sessionId'=s_id and item->>'kind'='لعب')<>1 then
   raise exception 'XO session requires a checkout receipt' using errcode='42501';
  end if;
  mode:=o->'billing'->>'mode';sale_ms:=(receipt->>'time')::numeric;
  expected_bill:=coalesce((o->>'fixed')::numeric,(o->>'rate')::numeric*greatest(1,ceil((sale_ms-(o->>'start')::numeric)/60000))/60);
  label:=(case t->>'type' when 'CAFE' then 'كافيه' else t->>'type' end)||' '||(t->>'n');
  if receipt->>'billingMode' is distinct from mode or receipt->>'table' is distinct from label
   or receipt->>'details' is distinct from label or receipt->'matches' is distinct from o->'matches'
   or receipt->'start' is distinct from o->'start' or receipt->>'customer' is distinct from o->>'customerLabel'
   or jsonb_typeof(receipt->'total') is distinct from 'number' or abs((receipt->>'total')::numeric-expected_bill)>.001 then
   raise exception 'Incorrect XO checkout receipt' using errcode='42501';
  end if;
  select coalesce(jsonb_agg(item order by i),'[]'::jsonb) into lines
   from jsonb_array_elements(a->'sales') with ordinality z(item,i) where item->>'sessionId'=s_id and item->>'kind'='سناك';
  if jsonb_array_length(lines)<>jsonb_array_length(o->'snacks') then raise exception 'XO checkout omits table orders' using errcode='42501';end if;
  for n in select generate_series(0,jsonb_array_length(lines)-1) loop
   x:=lines->(n::int);y:=o->'snacks'->(n::int);
   if x->>'channel' is distinct from 'طاولة' or x->>'table' is distinct from label
    or x->>'details' is distinct from y->>'name' or x->'qty' is distinct from y->'qty'
    or x->'total' is distinct from y->'total' or x->'cost' is distinct from y->'cost'
    or x->>'productId' is distinct from y->>'productId' or x->>'service' is distinct from y->>'service' then
     raise exception 'Incorrect XO table order receipt' using errcode='42501';
   end if;
  end loop;
 end loop;
 for x in select item from jsonb_array_elements(a->'sales') item
    where item->>'channel'='سفري' and not exists(select 1 from jsonb_array_elements(b->'sales') z where z->>'id'=item->>'id')
 loop
  if x->>'kind' is distinct from 'سناك' or x->>'service' is not null then raise exception 'Invalid takeaway receipt' using errcode='22023';end if;
  perform xo_private.cafe_check_line(x,b);
 end loop;
 if exists(
   with new_takeaway as (
     select z->>'productId' as pid, (z->>'qty')::numeric as qty
     from jsonb_array_elements(a->'sales') z
     where z->>'channel'='سفري' and not exists(select 1 from jsonb_array_elements(b->'sales') old_sale where old_sale->>'id'=z->>'id')
   ), new_table as (
     select i->>'productId' as pid, (i->>'qty')::numeric as qty
     from jsonb_array_elements(a->'tables') atab
     left join lateral (select otab->'session' as os from jsonb_array_elements(b->'tables') otab
        where otab->'session'->>'id'=atab->'session'->>'id'
        or (atab->'session'->>'id' is null and otab->'session'->'start'=atab->'session'->'start') limit 1) prior on true
     cross join lateral jsonb_array_elements(coalesce(nullif(atab->'session'->'snacks','null'::jsonb),'[]'::jsonb)) with ordinality z(i,j)
     where j>coalesce(jsonb_array_length(prior.os->'snacks'),0) and i->>'productId' is not null
   ), all_taken as (select pid,sum(qty) as qty from (select * from new_takeaway union all select * from new_table) d group by pid)
   select 1 from jsonb_array_elements(a->'products') ap join jsonb_array_elements(b->'products') bp on ap->>'id'=bp->>'id'
   left join all_taken q on q.pid=ap->>'id'
   where xo_private.cafe_price(ap->'qty')<>xo_private.cafe_price(bp->'qty')-coalesce(q.qty,0)
 ) then raise exception 'XO stock does not match orders' using errcode='42501';end if;
 if exists(select 1 from jsonb_array_elements(a->'sales') z
   where z->>'sessionId' is not null and not exists(select 1 from jsonb_array_elements(b->'sales') oz where oz->>'id'=z->>'id')
    and (not exists(select 1 from jsonb_array_elements(b->'tables') bt where bt->'session'->>'id'=z->>'sessionId')
      or exists(select 1 from jsonb_array_elements(a->'tables') atab where atab->'session'->>'id'=z->>'sessionId')))
 then raise exception 'XO receipt must close an active session' using errcode='42501';end if;
end $$;
revoke all on function xo_private.cafe_guard(jsonb,jsonb,text,numeric) from public,anon,authenticated;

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
 perform xo_private.cafe_guard(s.payload,next_payload,access_role,server_ms);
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
