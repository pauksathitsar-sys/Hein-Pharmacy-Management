-- Allow authenticated pharmacy members to write only the two local-parity
-- tables that are intentionally absent from the initial generic CRUD policy.
-- Stock adjustments are append-only audit records: no update/delete policy.
-- These policies do not upload data or bypass the UUID/FK mapping layer.

create policy "members insert product barcodes"
on public.product_barcodes
for insert
with check (public.is_pharmacy_member(pharmacy_id));

create policy "members update product barcodes"
on public.product_barcodes
for update
using (public.is_pharmacy_member(pharmacy_id))
with check (public.is_pharmacy_member(pharmacy_id));

create policy "members delete product barcodes"
on public.product_barcodes
for delete
using (public.is_pharmacy_member(pharmacy_id));

create policy "members insert stock adjustments"
on public.stock_adjustments
for insert
with check (public.is_pharmacy_member(pharmacy_id));

grant insert, update, delete on public.product_barcodes to authenticated;
grant insert on public.stock_adjustments to authenticated;
