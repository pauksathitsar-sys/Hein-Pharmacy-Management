#!/usr/bin/env python3
"""Repair only the approved broken Code and Price formulas in the original Sales sheet.

The four original worksheets, their order, styles, dimensions, tables and all
non-target cell values are preserved. Code resolves to Master_Sheet column A
(product No) by matching Sales!A (Drug) to Master_Sheet column B (Product Name).
Price resolves to Master_Sheet column D (Sale Price) by the same name match.
"""
from __future__ import annotations
import argparse
from pathlib import Path
from openpyxl import load_workbook

EXPECTED_SHEETS = ("Master_Sheet", "Sales", "Order", "Sheet1")
EXPECTED_SALES_HEADERS = ("Drug", "Code", "Qty", "Price", "Total")

def repair(path: Path, output: Path) -> int:
    wb = load_workbook(path, data_only=False)
    if tuple(wb.sheetnames[:4]) != EXPECTED_SHEETS:
        raise ValueError(f"Unexpected original worksheet order: {wb.sheetnames}")
    ws = wb["Sales"]
    headers = tuple(ws.cell(1, c).value for c in range(1, 6))
    if headers != EXPECTED_SALES_HEADERS:
        raise ValueError(f"Unexpected Sales headers: {headers!r}")
    changed = 0
    for row in range(2, ws.max_row + 1):
        # Keep every user-entered Drug/Qty/Total and all formatting unchanged.
        ws.cell(row, 2).value = (
            f'=IFERROR(INDEX(Master_Sheet!$A:$A,'
            f'MATCH(A{row},Master_Sheet!$B:$B,0)),"မတွေ့ပါ")'
        )
        ws.cell(row, 4).value = (
            f'=IFERROR(VLOOKUP(A{row},Master_Sheet!$B:$D,3,FALSE),0)'
        )
        changed += 2
    wb.save(output)
    return changed

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workbook", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    if not args.workbook.is_file():
        parser.error(f"Workbook not found: {args.workbook}")
    if args.workbook.resolve() == args.output.resolve():
        parser.error("Output must be a separate version; original file will not be overwritten.")
    count = repair(args.workbook, args.output)
    print(f"Updated {count} formula cells in Sales!B:D; saved new version: {args.output}")
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
