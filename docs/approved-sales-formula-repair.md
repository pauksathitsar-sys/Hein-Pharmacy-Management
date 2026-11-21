# Approved Sales formula repair

Owner approval received 2026-11-21 to repair the broken formulas in the existing
`Sales` worksheet while preserving its layout and formatting.

Only formula cells in columns B (Code) and D (Price), rows 2 through the existing
last row, are changed by `tools/repair_sales_formulas.py`.

- Code: returns `Master_Sheet` column A (product No) by matching Sales column A
  (Drug) against `Master_Sheet` column B (Product Name).
- Price: returns `Master_Sheet` column D (Sale Price) by the same product-name
  match.
- `#REF!` in these approved formula cells is removed.
- Drug, Qty, Total, headers, row/column dimensions, tables, styles and all other
  cells are left untouched.
- The tool refuses to overwrite the source workbook; output must be a separate
  version.

The formulas depend on the exporter updating the product-level Sale Price in
`Master_Sheet` column D from the app's cloud data. This formula repair itself
does not implement cloud export or deploy any scheduled job.
