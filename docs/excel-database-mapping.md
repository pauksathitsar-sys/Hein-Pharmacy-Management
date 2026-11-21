# Excel-to-database field mapping and export constraints

## Workbook structure verified from the supplied file

| Worksheet | Used content | Tables | Notes |
|---|---:|---|---|
| `Master_Sheet` | `A1:O683` | `Table2` | 15 visible headers; 682 named products in rows 2–683 |
| `Sales` | `A1:E51` | `Table1` | 50 data rows; Code and Price formulas are broken/invalid |
| `Order` | `A1:B4` | none | 3 order suggestion rows |
| `Sheet1` | `A1:P683` | `Table24` | duplicate catalogue-like sheet; column P is `Column1`; columns C:O are hidden |

Cells beyond the listed table ranges may contain formatting only. Preserve them when writing the workbook.

## Database fields available

- `products`: `id`, `pharmacy_id`, `name`, `name_key`, `barcode`, `min_stock`, timestamps, `deleted_at`, `version`.
- `batches`: `product_id`, `buying_cost`, `selling_price`, `qty`, `expiry_date`, `supplier_id`, `supplier_name_snapshot`, timestamps and soft-delete fields.
- `suppliers`: `id`, `name`, `phone`, `address`, `note`.
- `sales` and `sale_items`: receipt date/number, totals, product/batch, sold quantity, unit selling price and unit cost.
- `purchase_headers` and `purchase_items`: purchase date, supplier, product/batch, purchased quantity and cost.
- `stock_movements`: product/batch movement kind, quantity and timestamp.

## Safe field mapping

| Excel `Master_Sheet` column | Candidate source | Export rule / caveat |
|---|---|---|
| Product Name | `products.name` | Match by pharmacy-scoped product ID, not name alone |
| Buying cost | `batches.buying_cost` | Multiple batches may have different costs; choose an explicitly documented rule (e.g. latest active batch), not an arbitrary row |
| Sale Price | `batches.selling_price` | Multiple batches may differ; define a rule before flattening |
| ရောင်း | `sale_items.qty` | Could represent sold quantity for a selected period or all-time; workbook does not define period, so do not guess |
| Opening Stock2 | No direct current field | Cannot safely derive without agreed start date and complete movement history |
| လက်ကျန် | `SUM(batches.qty)` | Sum non-deleted batch quantities for the pharmacy |
| Stock Alert | `products.min_stock` plus aggregate quantity | Preserve workbook's threshold semantics; app currently alerts at `qty <= min_stock` |
| Expiry Date | `batches.expiry_date` | Product may have multiple batches/expiry dates; use earliest non-expired positive-stock batch only if approved, otherwise add a separate batch detail sheet |
| Expiry Status | Derived from batch expiry | Expired, expiring-soon (90 days), OK; do not hide expired stock |
| Min Qty | `products.min_stock` | Direct mapping |
| Supplier | `batches.supplier_name_snapshot` / `suppliers.name` | May be multiple suppliers per product; define latest-batch or multi-supplier display rule |
| Contact ph | `suppliers.phone` | Same multi-supplier caveat |

## Decisions required before production export

1. Should `ရောင်း` show today's sales, current month's sales, or all-time sold quantity?
2. Since one product can have several batches with different costs, prices, expiry dates and suppliers, should `Master_Sheet` show the latest active batch, or should export add a new `Batch_Details` sheet while keeping the original sheets intact?
3. `Opening Stock2` is a starting-balance field. If historical movement data is incomplete, do not invent it; preserve the template's existing value or leave it unchanged.
4. The `Sales` Code formula points to deleted `#REF!` ranges. The visible Master_Sheet has no Code/Barcode header. Database has `products.barcode` and `product_barcodes`, but no workbook destination column. Do not silently rewrite the formula or insert a column without approval.

## Export integrity requirements

- Use a private Storage bucket and pharmacy-specific object path.
- Keep uploaded template immutable; generate dated versions and update a latest pointer only after validation.
- Preserve all four original worksheet names, order, formatting, tables, widths, hidden columns and existing user-entered notes.
- Do not overwrite formula cells with cached values unless the formula repair is separately approved.
- Make the scheduled export idempotent and record status, timestamp, file path and error details.
- Compare exported product counts, batch stock totals and sales/purchase totals with database aggregates before marking a run successful.
- Never allow one pharmacy's data to be exported into another pharmacy's workbook.
## Live-data verification snapshot (2026-11-21)

Read-only counts in the connected Supabase project at audit time:

- `sales`: 0 rows
- `sale_items`: 0 rows
- `purchase_headers`: 1 row
- `purchase_items`: 1 row
- `stock_movements`: 1 row
- `stock_adjustments`: 0 rows

The current cloud project therefore does not contain historical sale line items from which an all-time `ရောင်း` quantity or a historical opening balance can be reconstructed. A daily export can only report transaction quantities actually recorded in the database after the app has started recording them. Do not infer past sales from the Excel template or invent opening balances.

## Proposed non-destructive batch detail strategy

Keep the four supplied worksheets and their existing columns intact. Add a fifth worksheet named `Batch_Details` only if the owner approves it. It would contain one row per active batch with product name, batch quantity, buying cost, selling price, expiry date, supplier and supplier phone. This avoids flattening several expiry dates and supplier lots into one misleading Master_Sheet row. The original `Master_Sheet` can remain a product-level summary, with its current stock shown as the sum of active batch quantities. No new sheet is added until approved.

## Owner approval

On 2026-11-21 the owner approved adding a fifth worksheet named `Batch_Details`. The four original worksheets must remain intact. The new sheet is designed as one row per active batch and is generated by `tools/add_batch_details_sheet.py`. The generator refuses to overwrite an existing `Batch_Details` sheet to protect any previously exported batch data. Live data population is a separate export step and must be validated before deployment.
