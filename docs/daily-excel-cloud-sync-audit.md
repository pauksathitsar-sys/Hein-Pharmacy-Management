# Daily Excel Cloud Sync — implementation audit

Status: development branch only; no production schema/data changes made.

## Confirmed source workbook
- Workbook: `Medicine_Stock_Master - Copy.xlsx`
- Sheets: `Master_Sheet`, `Sales`, `Order`, `Sheet1`
- `Master_Sheet`: Excel table `Table2`, range `A1:O683`; 682 non-empty product names.
- `Sheet1`: Excel table `Table24`, range `A1:P683`; duplicate-style catalogue sheet with an extra `Column1`.
- `Sales`: Excel table `Table1`, range `A1:E51`.
- `Order`: 3 data rows plus header.
- `Sales!B2:B50` contains 49 broken formulas with `#REF!`. The other Sales columns also use structured table formulas; do not blindly rewrite them.
- Master catalogue headers A:O: No, Product Name, Buying cost, Sale Price, ရောင်း, Opening Stock2, လက်ကျန်, Stock Alert, Expiry Date, Expiry Status, Min Qty, Supplier, Remark, To buy, Contact ph.

## Confirmed production state (read-only inspection)
- `public.products`: 680 rows
- `public.batches`: 683 rows
- `public.suppliers`: 83 rows
- Private Storage bucket `pharmacy-files`: not present
- No Edge Functions currently deployed.
- `pg_cron` is listed as an available extension, but the `cron` schema/job relation was not present in the inspected database.
- Existing app code already has a low-stock alert query and expiry alerts with a 90-day window. Reuse and validate this rather than duplicating alert logic.

## Safety and design decisions
1. Supabase database remains the source of truth. Excel is a generated report/template, not a second writable database.
2. Export once per day at 23:59 Asia/Yangon. Use an idempotent run key/date so retries do not duplicate ledger rows.
3. Keep the uploaded template immutable. Write output to a versioned object path; only update the `latest` pointer after successful validation. Preserve previous versions.
4. Never modify/delete production catalogue, sales, purchases, stock movements, users, RLS policies, or functions as part of this feature.
5. Do not deploy a cron job or service-role function until storage policies, pharmacy scoping, secret handling, and export tests are reviewed.
6. Export must preserve all four worksheets, styles, widths, merged cells, table definitions and formulas where possible. Formula recalculation is not guaranteed by server-side XLSX libraries; validate formula cells and cached values separately.
7. Repairing the 49 broken Sales lookup formulas is a separate template-maintenance step. Confirm intended lookup column before changing formulas; likely product code/barcode mapping must be checked against the catalogue headers.
8. The current alert implementation checks low stock when aggregate batch quantity is less than or equal to product min_stock and expiry within 90 days. Validate edge cases and ensure expired items are separately identified.

## Required implementation/test gates
- Map each workbook column to the correct normalized database fields, including batch-level expiry/supplier and sale/purchase ledger history.
- Confirm whether workbook is a pharmacy-specific template and ensure export is scoped to that pharmacy.
- Test export on a copy of the workbook; assert all four sheet names and table ranges survive.
- Compare stock totals and sales/purchase totals against database queries.
- Test failed export retry, duplicate retry, missing template, expired batches, zero stock and concurrent writes.
- Only after tests pass: deploy private Storage bucket/policies, Edge Function, and 23:59 Asia/Yangon schedule.
- Provide a downloadable versioned workbook and a last-export status in the app.

## Current progress
- Created this isolated branch from `fix/windows-cloud-sync-production-errors`.
- No changes have been deployed to Supabase production.