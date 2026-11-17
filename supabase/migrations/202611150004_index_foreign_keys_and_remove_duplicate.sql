-- Add covering indexes for public-schema foreign keys identified by the
-- Supabase Performance Advisor. Index names are stable hashes of FK names.
do $$
declare
  fk record;
  v_columns text;
  v_index_name text;
  v_has_covering_index boolean;
begin
  for fk in
    select c.oid, c.conname, c.conrelid, c.conkey
    from pg_constraint c
    join pg_class t on t.oid = c.conrelid
    join pg_namespace n on n.oid = t.relnamespace
    where c.contype = 'f'
      and n.nspname = 'public'
    order by t.relname, c.conname
  loop
    -- Do not create a duplicate when an existing non-partial B-tree index
    -- already starts with all FK columns in the same order.
    select exists (
      select 1
      from pg_index i
      join pg_class ix on ix.oid = i.indexrelid
      join pg_am am on am.oid = ix.relam
      where i.indrelid = fk.conrelid
        and i.indisvalid
        and i.indpred is null
        and am.amname = 'btree'
        and i.indnkeyatts >= cardinality(fk.conkey)
        and (i.indkey::smallint[])[0:cardinality(fk.conkey)-1] = fk.conkey
    ) into v_has_covering_index;

    if not v_has_covering_index then
      select string_agg(format('%I', a.attname), ', ' order by k.ordinality)
        into v_columns
      from unnest(fk.conkey) with ordinality as k(attnum, ordinality)
      join pg_attribute a
        on a.attrelid = fk.conrelid and a.attnum = k.attnum;

      v_index_name := 'fk_idx_' || substr(md5(fk.conname), 1, 16);
      execute format(
        'create index if not exists %I on %s (%s)',
        v_index_name, fk.conrelid::regclass, v_columns
      );
    end if;
  end loop;
end
$$;

-- This index is identical to the pharmacies primary-key index.
drop index if exists public.pharmacies_id_tenant_uidx;

-- Evaluate the JWT user ID once per statement in the device RLS policy.
drop policy if exists "members manage own devices" on public.devices;
create policy "members manage own devices" on public.devices
for all
using (
  public.is_pharmacy_member(pharmacy_id)
  and user_id = (select auth.uid())
)
with check (
  public.is_pharmacy_member(pharmacy_id)
  and user_id = (select auth.uid())
);
