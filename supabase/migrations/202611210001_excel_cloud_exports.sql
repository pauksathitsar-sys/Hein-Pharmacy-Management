-- Daily Excel exports: non-destructive, pharmacy-scoped storage and audit log.
create table if not exists public.excel_export_runs (
  id uuid primary key default gen_random_uuid(),
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  export_date date not null,
  version integer not null default 1 check (version > 0),
  storage_path text not null,
  status text not null check (status in ('started','completed','failed')),
  products_count integer not null default 0,
  sale_lines_count integer not null default 0,
  purchase_lines_count integer not null default 0,
  batch_lines_count integer not null default 0,
  file_sha256 text,
  error_message text,
  started_at timestamptz not null default now(),
  completed_at timestamptz,
  created_by uuid references auth.users(id),
  unique (pharmacy_id, export_date, version)
);
alter table public.excel_export_runs enable row level security;
drop policy if exists excel_export_runs_member_read on public.excel_export_runs;
create policy excel_export_runs_member_read on public.excel_export_runs
for select using (public.is_pharmacy_member(pharmacy_id));
grant select on public.excel_export_runs to authenticated;

insert into storage.buckets (id,name,public,file_size_limit,allowed_mime_types)
values ('pharmacy-excel','pharmacy-excel',false,26214400,
  array['application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'])
on conflict (id) do update set public=false,
  file_size_limit=excluded.file_size_limit,
  allowed_mime_types=excluded.allowed_mime_types;

drop policy if exists pharmacy_excel_member_read on storage.objects;
create policy pharmacy_excel_member_read on storage.objects
for select to authenticated using (
  bucket_id='pharmacy-excel'
  and (storage.foldername(name))[1] in (
    select m.pharmacy_id::text from public.pharmacy_members m
    where m.user_id=auth.uid() and m.active=true
  )
);
drop policy if exists pharmacy_excel_owner_template_write on storage.objects;
create policy pharmacy_excel_owner_template_write on storage.objects
for insert to authenticated with check (
  bucket_id='pharmacy-excel'
  and (storage.foldername(name))[1] in (
    select m.pharmacy_id::text from public.pharmacy_members m
    where m.user_id=auth.uid() and m.active=true and m.role='owner'
  )
);
drop policy if exists pharmacy_excel_owner_template_update on storage.objects;
create policy pharmacy_excel_owner_template_update on storage.objects
for update to authenticated using (
  bucket_id='pharmacy-excel'
  and (storage.foldername(name))[1] in (
    select m.pharmacy_id::text from public.pharmacy_members m
    where m.user_id=auth.uid() and m.active=true and m.role='owner'
  )
) with check (
  bucket_id='pharmacy-excel'
  and (storage.foldername(name))[1] in (
    select m.pharmacy_id::text from public.pharmacy_members m
    where m.user_id=auth.uid() and m.active=true and m.role='owner'
  )
);
