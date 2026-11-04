-- Hein Pharmacy: initial multi-device cloud schema.
-- Apply only to a NEW/staging Supabase project after reviewing this migration.
-- Existing Android SQLite data is NOT uploaded by this migration.

create extension if not exists pgcrypto;

create table if not exists public.pharmacies (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  timezone text not null default 'Asia/Yangon',
  created_at timestamptz not null default now()
);

create table if not exists public.pharmacy_members (
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null check (role in ('owner','staff')),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  primary key (pharmacy_id, user_id)
);

create table if not exists public.devices (
  id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  label text not null,
  platform text not null check (platform in ('android','web','windows')),
  last_seen_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists public.suppliers (
  id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  name text not null,
  phone text,
  address text,
  note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (pharmacy_id, name)
);

create table if not exists public.products (
  id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  name text not null,
  name_key text not null,
  barcode text,
  min_stock numeric(14,3) not null default 0 check (min_stock >= 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  version bigint not null default 1,
  unique (pharmacy_id, name_key)
);
create index if not exists products_pharmacy_updated_idx on public.products(pharmacy_id, updated_at);

create table if not exists public.batches (
  id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  product_id uuid not null references public.products(id),
  buying_cost numeric(14,2) check (buying_cost is null or buying_cost >= 0),
  selling_price numeric(14,2) check (selling_price is null or selling_price >= 0),
  qty numeric(14,3) not null default 0,
  expiry_date date,
  supplier_id uuid references public.suppliers(id),
  supplier_name_snapshot text,
  source_key text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  version bigint not null default 1,
  check (qty >= 0),
  unique (pharmacy_id, source_key)
);
create index if not exists batches_pharmacy_product_idx on public.batches(pharmacy_id, product_id);
create index if not exists batches_pharmacy_expiry_idx on public.batches(pharmacy_id, expiry_date);

create table if not exists public.purchase_headers (
  id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  supplier_id uuid references public.suppliers(id),
  supplier_name_snapshot text,
  created_at timestamptz not null,
  total numeric(14,2) not null default 0 check (total >= 0),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  version bigint not null default 1
);

create table if not exists public.purchase_items (
  id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  purchase_id uuid not null references public.purchase_headers(id),
  product_id uuid not null references public.products(id),
  batch_id uuid references public.batches(id),
  qty numeric(14,3) not null check (qty > 0),
  cost numeric(14,2) not null check (cost >= 0),
  created_at timestamptz not null default now()
);

create table if not exists public.sales (
  id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  created_at timestamptz not null,
  total numeric(14,2) not null default 0 check (total >= 0),
  receipt_number text not null,
  profit numeric(14,2) not null default 0,
  device_id uuid references public.devices(id),
  sync_state text not null default 'confirmed' check (sync_state in ('pending','confirmed','conflict','rejected')),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  unique (pharmacy_id, receipt_number)
);
create index if not exists sales_pharmacy_created_idx on public.sales(pharmacy_id, created_at);

create table if not exists public.sale_items (
  id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  sale_id uuid not null references public.sales(id),
  product_id uuid not null references public.products(id),
  batch_id uuid references public.batches(id),
  qty numeric(14,3) not null check (qty > 0),
  unit_price numeric(14,2) not null check (unit_price >= 0),
  unit_cost numeric(14,2) not null check (unit_cost >= 0),
  created_at timestamptz not null default now()
);

create table if not exists public.expenses (
  id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  category text not null,
  amount numeric(14,2) not null check (amount >= 0),
  description text,
  created_at timestamptz not null,
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  version bigint not null default 1
);

create table if not exists public.stock_movements (
  id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  product_id uuid not null references public.products(id),
  batch_id uuid references public.batches(id),
  kind text not null,
  qty numeric(14,3) not null,
  created_at timestamptz not null,
  device_id uuid references public.devices(id),
  operation_id uuid,
  unique (pharmacy_id, operation_id)
);
create index if not exists stock_movements_pharmacy_created_idx on public.stock_movements(pharmacy_id, created_at);

create table if not exists public.sync_operations (
  operation_id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  device_id uuid references public.devices(id),
  entity_type text not null,
  entity_id uuid not null,
  operation text not null check (operation in ('upsert','delete','sale')),
  status text not null default 'accepted' check (status in ('accepted','conflict','rejected')),
  response jsonb,
  created_at timestamptz not null default now()
);

create table if not exists public.monthly_closings (
  id uuid primary key default gen_random_uuid(),
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  period_start date not null,
  period_end date not null,
  closed_at timestamptz not null default now(),
  closed_by uuid references auth.users(id),
  status text not null default 'closed' check (status in ('closed','reopened')),
  summary jsonb not null,
  export_version integer not null default 1,
  reopen_reason text,
  unique (pharmacy_id, period_start),
  check (period_end >= period_start)
);

create table if not exists public.monthly_closing_stock (
  closing_id uuid not null references public.monthly_closings(id) on delete cascade,
  product_id uuid not null,
  batch_id uuid not null,
  product_name text not null,
  quantity numeric(14,3) not null,
  unit_cost numeric(14,2) not null,
  stock_value numeric(14,2) not null,
  expiry_date date,
  supplier_name text,
  primary key (closing_id, batch_id)
);

create or replace function public.is_pharmacy_member(target_pharmacy uuid)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.pharmacy_members m
    where m.pharmacy_id = target_pharmacy
      and m.user_id = auth.uid()
      and m.active = true
  );
$$;

create or replace function public.is_pharmacy_owner(target_pharmacy uuid)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.pharmacy_members m
    where m.pharmacy_id = target_pharmacy
      and m.user_id = auth.uid()
      and m.role = 'owner'
      and m.active = true
  );
$$;

alter table public.pharmacies enable row level security;
alter table public.pharmacy_members enable row level security;
alter table public.devices enable row level security;
alter table public.suppliers enable row level security;
alter table public.products enable row level security;
alter table public.batches enable row level security;
alter table public.purchase_headers enable row level security;
alter table public.purchase_items enable row level security;
alter table public.sales enable row level security;
alter table public.sale_items enable row level security;
alter table public.expenses enable row level security;
alter table public.stock_movements enable row level security;
alter table public.sync_operations enable row level security;
alter table public.monthly_closings enable row level security;
alter table public.monthly_closing_stock enable row level security;

-- Membership is provisioned by a trusted owner/admin process. Clients cannot
-- grant themselves membership or promote themselves to owner.
create policy "members read own pharmacy" on public.pharmacies
for select using (public.is_pharmacy_member(id));

create policy "members read pharmacy membership" on public.pharmacy_members
for select using (public.is_pharmacy_member(pharmacy_id));

create policy "members manage own devices" on public.devices
for all using (public.is_pharmacy_member(pharmacy_id) and user_id = auth.uid())
with check (public.is_pharmacy_member(pharmacy_id) and user_id = auth.uid());

do $$
declare t text;
begin
  foreach t in array array[
    'suppliers','products','batches','purchase_headers','purchase_items',
    'sales','sale_items','expenses','stock_movements','sync_operations'
  ] loop
    execute format(
      'create policy %I on public.%I for select using (public.is_pharmacy_member(pharmacy_id))',
      t || '_member_select', t
    );
    execute format(
      'create policy %I on public.%I for insert with check (public.is_pharmacy_member(pharmacy_id))',
      t || '_member_insert', t
    );
    execute format(
      'create policy %I on public.%I for update using (public.is_pharmacy_member(pharmacy_id)) with check (public.is_pharmacy_member(pharmacy_id))',
      t || '_member_update', t
    );
    execute format(
      'create policy %I on public.%I for delete using (public.is_pharmacy_owner(pharmacy_id))',
      t || '_owner_delete', t
    );
  end loop;
end $$;

create policy "members read monthly closings" on public.monthly_closings
for select using (public.is_pharmacy_member(pharmacy_id));
create policy "owners create monthly closings" on public.monthly_closings
for insert with check (public.is_pharmacy_owner(pharmacy_id));
create policy "owners update monthly closings" on public.monthly_closings
for update using (public.is_pharmacy_owner(pharmacy_id))
with check (public.is_pharmacy_owner(pharmacy_id));
create policy "members read closing stock" on public.monthly_closing_stock
for select using (
  exists (select 1 from public.monthly_closings c
    where c.id = closing_id and public.is_pharmacy_member(c.pharmacy_id))
);
create policy "owners create closing stock" on public.monthly_closing_stock
for insert with check (
  exists (select 1 from public.monthly_closings c
    where c.id = closing_id and public.is_pharmacy_owner(c.pharmacy_id))
);

grant usage on schema public to authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant execute on function public.is_pharmacy_member(uuid) to authenticated;
grant execute on function public.is_pharmacy_owner(uuid) to authenticated;
