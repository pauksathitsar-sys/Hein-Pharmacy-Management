-- Hein Pharmacy: parity objects required by the current Android SQLite schema.
-- Apply only after reviewing on a NEW/staging Supabase project.
-- This migration does not import, update, or delete any pharmacy data.

create table if not exists public.product_barcodes (
  id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  product_id uuid not null references public.products(id),
  barcode text not null,
  kind text not null default 'manufacturer'
    check (kind in ('manufacturer','internal')),
  created_at timestamptz not null default now(),
  unique (pharmacy_id, barcode)
);
create index if not exists product_barcodes_product_idx
  on public.product_barcodes(pharmacy_id, product_id);

create table if not exists public.stock_adjustments (
  id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  product_id uuid not null references public.products(id),
  system_qty numeric(14,3) not null,
  counted_qty numeric(14,3) not null check (counted_qty >= 0),
  difference numeric(14,3) not null,
  reason text not null check (length(trim(reason)) > 0),
  created_at timestamptz not null,
  device_id uuid references public.devices(id),
  operation_id uuid not null,
  unique (pharmacy_id, operation_id)
);
create index if not exists stock_adjustments_pharmacy_created_idx
  on public.stock_adjustments(pharmacy_id, created_at desc);

alter table public.product_barcodes enable row level security;
alter table public.stock_adjustments enable row level security;

create policy "members read product barcodes" on public.product_barcodes
for select using (public.is_pharmacy_member(pharmacy_id));
create policy "members read stock adjustments" on public.stock_adjustments
for select using (public.is_pharmacy_member(pharmacy_id));

-- Internal and manufacturer barcode values are both unique within a pharmacy.
-- Writes will be exposed through authenticated, validated sync operations.
grant select on public.product_barcodes, public.stock_adjustments to authenticated;

