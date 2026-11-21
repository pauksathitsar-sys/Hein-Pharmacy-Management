#!/usr/bin/env python3
"""Read-only structural validator for the Hein Pharmacy master workbook."""
from __future__ import annotations
import argparse
import sys
from pathlib import Path
from openpyxl import load_workbook

EXPECTED_SHEETS = ("Master_Sheet", "Sales", "Order", "Sheet1")
MASTER_HEADERS = (
    "No", "Product Name", "Buying cost", "Sale Price", "ရောင်း",
    "Opening Stock2", "လက်ကျန်", "Stock Alert", "Expiry Date",
    "Expiry Status", "Min Qty", "Supplier", "Remark", "To buy", "Contact ph",
)

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workbook", type=Path)
    args = parser.parse_args()
    if not args.workbook.is_file():
        print(f"ERROR: workbook not found: {args.workbook}")
        return 1
    wb = load_workbook(args.workbook, data_only=False, read_only=False)
    errors: list[str] = []
    warnings: list[str] = []
    missing = [name for name in EXPECTED_SHEETS if name not in wb.sheetnames]
    if missing:
        errors.append("Missing worksheets: " + ", ".join(missing))
    else:
        print("Worksheets:", ", ".join(wb.sheetnames))
    if "Master_Sheet" in wb.sheetnames:
        ws = wb["Master_Sheet"]
        headers = tuple(ws.cell(1, col).value for col in range(1, len(MASTER_HEADERS) + 1))
        if headers != MASTER_HEADERS:
            errors.append(f"Master_Sheet headers differ: {headers!r}")
        products = sum(1 for row in ws.iter_rows(min_row=2, max_col=2, values_only=True) if row[1] not in (None, ""))
        print(f"Master_Sheet products: {products}; table names: {list(ws.tables.keys())}")
        for row in ws.iter_rows():
            for cell in row:
                if isinstance(cell.value, str) and "#REF!" in cell.value:
                    errors.append(f"Broken reference in {ws.title}!{cell.coordinate}: {cell.value}")
    if "Sales" in wb.sheetnames:
        ws = wb["Sales"]
        print(f"Sales rows: {max(0, ws.max_row - 1)}; table names: {list(ws.tables.keys())}")
        ref_cells = []
        for row in ws.iter_rows():
            for cell in row:
                if isinstance(cell.value, str) and "#REF!" in cell.value:
                    ref_cells.append(cell.coordinate)
        if ref_cells:
            warnings.append(f"Sales contains #REF! formulas/cells: {', '.join(ref_cells[:20])}")
        for row in range(2, ws.max_row + 1):
            formula = ws.cell(row, 4).value
            if isinstance(formula, str) and formula.startswith("=") and "VLOOKUP" in formula.upper():
                # This workbook's known formula uses C:D as a 2-column range but index 4.
                if "C:$D" in formula and ",4," in formula.replace(" ", ""):
                    warnings.append(f"Sales!D{row} uses VLOOKUP index 4 with a two-column range")
                    break
    for warning in warnings:
        print("WARNING:", warning)
    for error in errors:
        print("ERROR:", error)
    if not errors and not warnings:
        print("PASS: no structural or formula warnings detected")
    return 1 if errors or warnings else 0

if __name__ == "__main__":
    sys.exit(main())