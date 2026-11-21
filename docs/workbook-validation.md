# Workbook validation utility

This utility performs read-only checks against the pharmacy's Excel master workbook. It does not repair or rewrite the source file.

## Usage

```bash
python -m pip install openpyxl
python tools/validate_master_workbook.py path/to/Medicine_Stock_Master.xlsx
```

Exit code 0 means structural checks passed. Exit code 1 means one or more warnings/errors need review. Formula errors are reported, not silently rewritten.

Expected worksheets: `Master_Sheet`, `Sales`, `Order`, `Sheet1`.

The `Sales` sheet currently has broken `#REF!` formulas in the Code lookup column. The Price formula also uses a two-column lookup range with a column index of four, so the formula is invalid. The intended Code field is not present in the visible `Master_Sheet` header list. Do not auto-repair until the desired source field (product barcode/code vs product number) is confirmed.