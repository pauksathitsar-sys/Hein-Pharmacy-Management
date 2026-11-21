#!/usr/bin/env python3
"""Add an empty, consistently formatted Batch_Details worksheet without altering existing sheets."""
from __future__ import annotations
import argparse
from copy import copy
from pathlib import Path
from openpyxl import load_workbook
from openpyxl.styles import Alignment, Font, PatternFill
from openpyxl.utils import get_column_letter

HEADERS = (
    "Product ID", "Product Name", "Batch ID", "Batch Qty", "Buying Cost",
    "Sale Price", "Expiry Date", "Expiry Status", "Supplier", "Supplier Phone", "Last Updated",
)
WIDTHS = (38, 30, 38, 14, 16, 16, 16, 20, 26, 20, 22)
REQUIRED_SHEETS = ("Master_Sheet", "Sales", "Order", "Sheet1")

def add_sheet(source: Path, destination: Path) -> None:
    if not source.is_file():
        raise FileNotFoundError(source)
    wb = load_workbook(source, data_only=False)
    missing = [name for name in REQUIRED_SHEETS if name not in wb.sheetnames]
    if missing:
        raise ValueError(f"Missing required worksheets: {missing}")
    if "Batch_Details" in wb.sheetnames:
        raise ValueError("Batch_Details already exists; refusing to overwrite existing data")
    ws = wb.create_sheet("Batch_Details")
    reference = wb["Master_Sheet"]["A1"]
    for col, value in enumerate(HEADERS, 1):
        cell = ws.cell(1, col, value)
        if reference.has_style:
            cell._style = copy(reference._style)
        cell.fill = PatternFill(fill_type="solid", fgColor="008C5A")
        cell.font = Font(name="Arial", size=10, bold=True, color="FFFFFF")
        cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
    for col, width in enumerate(WIDTHS, 1):
        ws.column_dimensions[get_column_letter(col)].width = width
    ws.row_dimensions[1].height = 32
    ws.freeze_panes = "A2"
    ws.auto_filter.ref = f"A1:{get_column_letter(len(HEADERS))}1"
    ws.sheet_view.showGridLines = False
    ws.sheet_view.zoomScale = 90
    ws.sheet_properties.tabColor = "008C5A"
    destination.parent.mkdir(parents=True, exist_ok=True)
    wb.save(destination)

def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    add_sheet(args.source, args.destination)
    print(f"Created {args.destination}")

if __name__ == "__main__":
    main()