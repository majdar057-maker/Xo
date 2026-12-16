-- Table starts use the authoritative scoped document instead of a browser's
-- cached sales records. The existing guarded save remains the only writer.
create or replace function public.xo_start_table(expected bigint, table_id text, new_session jsonb)
returns boolean language plpgsql security definer set search_path = '' as $$
declare state jsonb; payload jsonb; current_table jsonb; positions integer[]; slot integer; table_path text[];
begin
 if expected is null or expected<0 or length(coalesce(table_id,'')) not between 1 and 120
    or jsonb_typeof(new_session) is distinct from 'object'
    or length(coalesce(new_session->>'id','')) not between 1 and 120
    or jsonb_typeof(new_session->'billing') is distinct from 'object'
    or jsonb_typeof(new_session->'start') is distinct from 'number'
    or (new_session->'end' is distinct from 'null'::jsonb and jsonb_typeof(new_session->'end') is distinct from 'number')
 then raise exception 'Invalid XO table start' using errcode='22023'; end if;

 -- xo_read verifies a live session and XO membership and role-scopes sales.
 state:=public.xo_read();
 if state is null or (state->>'revision')::bigint is distinct from expected then return false; end if;
 payload:=state->'payload';
 if jsonb_typeof(payload->'shift') is distinct from 'object' then
   raise exception 'Open an XO shift before starting a table' using errcode='22023';
 end if;
 select array_agg((ordinality-1)::integer) into positions
 from jsonb_array_elements(payload->'tables') with ordinality as x(t,ordinality)
 where t->>'id'=table_id;
 if coalesce(cardinality(positions),0)<>1 then return false; end if;
 slot:=positions[1];current_table:=payload->'tables'->slot;
 if current_table->>'status'='صيانة' or jsonb_typeof(current_table->'session')='object' then return false; end if;
 table_path:=array['tables',slot::text];
 payload:=jsonb_set(payload,table_path,current_table||jsonb_build_object('status','مشغولة','session',new_session));
 -- Revision is checked under lock by xo_save. Existing authorization,
 -- billing, inventory and receipt validation remain in force.
 return public.xo_save(expected,payload);
end $$;
revoke all on function public.xo_start_table(bigint,text,jsonb) from public, anon, authenticated;
grant execute on function public.xo_start_table(bigint,text,jsonb) to authenticated;
