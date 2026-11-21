create table if not exists public.patients (
  id uuid primary key default gen_random_uuid(),
  pharmacy_id uuid not null references public.pharmacies(id) on delete restrict,
  patient_code text not null default ('PT-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10))),
  full_name text not null check (length(btrim(full_name)) > 0),
  age integer check (age is null or age between 0 and 125),
  date_of_birth date,
  gender text check (gender is null or gender in ('male','female','other','prefer_not_to_say')),
  phone text,
  address text,
  general_note text,
  consent_recorded boolean not null default false,
  consent_recorded_at timestamptz,
  archived_at timestamptz,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (pharmacy_id, patient_code),
  unique (id, pharmacy_id)
);

create table if not exists public.patient_visits (
  id uuid primary key default gen_random_uuid(),
  pharmacy_id uuid not null references public.pharmacies(id) on delete restrict,
  patient_id uuid not null,
  visit_date timestamptz not null default now(),
  sale_id uuid references public.sales(id) on delete set null,
  symptoms_or_request text,
  doctor_instructions text,
  general_note text,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  foreign key (patient_id, pharmacy_id) references public.patients(id, pharmacy_id) on delete restrict,
  unique (id, pharmacy_id)
);

create table if not exists public.patient_medications (
  id uuid primary key default gen_random_uuid(),
  pharmacy_id uuid not null references public.pharmacies(id) on delete restrict,
  patient_id uuid not null,
  visit_id uuid,
  product_id uuid references public.products(id) on delete set null,
  medicine_name text not null check (length(btrim(medicine_name)) > 0),
  quantity numeric(14,3) check (quantity is null or quantity >= 0),
  dosage text,
  instructions text,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  foreign key (patient_id, pharmacy_id) references public.patients(id, pharmacy_id) on delete restrict,
  foreign key (visit_id, pharmacy_id) references public.patient_visits(id, pharmacy_id) on delete set null
);

create index if not exists patients_pharmacy_name_idx on public.patients (pharmacy_id, lower(full_name)) where archived_at is null;
create index if not exists patient_visits_patient_date_idx on public.patient_visits (pharmacy_id, patient_id, visit_date desc);
create index if not exists patient_medications_patient_date_idx on public.patient_medications (pharmacy_id, patient_id, created_at desc);

alter table public.patients enable row level security;
alter table public.patient_visits enable row level security;
alter table public.patient_medications enable row level security;

grant select, insert, update on public.patients to authenticated;
grant select, insert, update on public.patient_visits to authenticated;
grant select, insert, update on public.patient_medications to authenticated;

drop policy if exists patients_owner_select on public.patients;
create policy patients_owner_select on public.patients for select to authenticated using (public.is_pharmacy_owner(pharmacy_id));
drop policy if exists patients_owner_insert on public.patients;
create policy patients_owner_insert on public.patients for insert to authenticated with check (public.is_pharmacy_owner(pharmacy_id));
drop policy if exists patients_owner_update on public.patients;
create policy patients_owner_update on public.patients for update to authenticated using (public.is_pharmacy_owner(pharmacy_id)) with check (public.is_pharmacy_owner(pharmacy_id));

drop policy if exists patient_visits_owner_select on public.patient_visits;
create policy patient_visits_owner_select on public.patient_visits for select to authenticated using (public.is_pharmacy_owner(pharmacy_id));
drop policy if exists patient_visits_owner_insert on public.patient_visits;
create policy patient_visits_owner_insert on public.patient_visits for insert to authenticated with check (public.is_pharmacy_owner(pharmacy_id));
drop policy if exists patient_visits_owner_update on public.patient_visits;
create policy patient_visits_owner_update on public.patient_visits for update to authenticated using (public.is_pharmacy_owner(pharmacy_id)) with check (public.is_pharmacy_owner(pharmacy_id));

drop policy if exists patient_medications_owner_select on public.patient_medications;
create policy patient_medications_owner_select on public.patient_medications for select to authenticated using (public.is_pharmacy_owner(pharmacy_id));
drop policy if exists patient_medications_owner_insert on public.patient_medications;
create policy patient_medications_owner_insert on public.patient_medications for insert to authenticated with check (public.is_pharmacy_owner(pharmacy_id));
drop policy if exists patient_medications_owner_update on public.patient_medications;
create policy patient_medications_owner_update on public.patient_medications for update to authenticated using (public.is_pharmacy_owner(pharmacy_id)) with check (public.is_pharmacy_owner(pharmacy_id));
