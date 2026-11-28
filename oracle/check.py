"""Compare Roc XLSX snapshots with an independent ZIP/XML reader and LibreOffice.

Run from any working directory. Add --soffice PATH to exercise both the read
and write sides with LibreOffice Calc. The harness builds the Roc driver once.
"""

import argparse
import csv
import difflib
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
from zipfile import ZipFile

from make_fixtures import corpus
from snapshot import VERSION, pretty, snapshot

ROOT = Path(__file__).resolve().parent.parent
LOCAL_HEADER = struct.Struct("<4s5H3I2H")
CREATED = [
    ["Item", "Note"],
    ["007", "  padded  "],
    ["🥝", "José & 李"],
    ["=1+1", "a\nb"],
    ["_x0041_", "a\rb"],
    ["", "a\x07b"],
]
# Independently known content of calc-fixture.fods.
CALC_INPUT = [
    ("Source & calc", {
        "A1": ("text", "Item", None),
        "B1": ("text", "Quantity", None),
        "C1": ("text", "Double", None),
        "D1": ("text", "Ready", None),
        "A2": ("text", "Notebook", None),
        "B2": ("number", 4.0, None),
        "C2": ("number", 8.0, "B2*2"),
        "D2": ("boolean", True, None),
        "A3": ("text", "Pencil Ω", None),
        "B3": ("number", 5.0, None),
        "C3": ("number", 10.0, "B3*2"),
        "D3": ("boolean", False, None),
    }),
    ("Lookup Ω", {"D3": ("text", "Second sheet", None)}),
]


def run(*command):
    proc = subprocess.run(command, capture_output=True, text=True, encoding="utf-8", timeout=180)
    if proc.returncode:
        raise RuntimeError(f"{command!r} exited {proc.returncode}\n{proc.stdout}{proc.stderr}")
    return proc.stdout


def same(label, expected, actual):
    if expected != actual:
        diff = "".join(difflib.unified_diff(
            pretty(expected).splitlines(keepends=True),
            pretty(actual).splitlines(keepends=True),
            fromfile="expected",
            tofile="actual",
        ))
        raise AssertionError(f"{label}\n{diff}")


def utf8(field):
    return bytes.fromhex(field).decode()


def roc_snapshot(driver, workbook):
    lines = iter(run(driver, "snapshot", workbook).splitlines())
    if next(lines, None) != VERSION:
        raise ValueError(f"{workbook}: incorrect Roc snapshot version")
    date_header = next(lines, "")
    if date_header not in ("D\t1900", "D\t1904"):
        raise ValueError(f"{workbook}: missing or invalid Roc snapshot date system")
    sheets = []
    rows = cells = cell = None
    for line in lines:
        match line.split("\t"):
            case ["S", name, visibility]:
                rows = []
                sheets.append({"name": utf8(name), "visibility": visibility, "rows": rows})
                cells = cell = None
            case ["R", number] if rows is not None:
                cells = []
                rows.append({"number": int(number), "cells": cells})
                cell = None
            case ["C", reference, column, style, kind, value] if cells is not None:
                value = utf8(value)
                if kind == "blank":
                    value = None
                elif kind == "boolean":
                    value = {"true": True, "false": False}[value]
                cell = {
                    "reference": utf8(reference), "column": int(column), "style": int(style),
                    "kind": kind, "value": value, "formula": None,
                }
                cells.append(cell)
            case ["F", *fields] if cell is not None and cell["formula"] is None:
                cell["formula"] = roc_formula(workbook, fields)
            case _:
                raise ValueError(f"{workbook}: malformed or misplaced snapshot record {line!r}")
    return {"version": VERSION, "date_system": date_header[2:], "sheets": sheets}


def roc_formula(workbook, fields):
    match fields:
        case ["formula", text]:
            return {"kind": "formula", "text": utf8(text)}
        case ["shared", group, text, cells]:
            return {"kind": "shared", "group": int(group), "text": utf8(text), "range": utf8(cells)}
        case ["shared", group]:
            return {"kind": "shared", "group": int(group)}
        case ["array", text, cells]:
            return {"kind": "array", "text": utf8(text), "range": utf8(cells)}
        case ["dataTable", cells, *inputs] if inputs and len(inputs) % 2 == 0:
            named = dict(zip(inputs[::2], map(utf8, inputs[1::2])))
            if set(named) not in ({"row"}, {"column"}, {"row", "column"}):
                raise ValueError(f"{workbook}: malformed data table inputs {inputs!r}")
            return {"kind": "dataTable", "range": utf8(cells), "input": named}
    raise ValueError(f"{workbook}: malformed formula record {fields!r}")


def compressed(file, entry):
    file.seek(entry.header_offset)
    signature, *_, name_size, extra_size = LOCAL_HEADER.unpack(file.read(LOCAL_HEADER.size))
    if signature != b"PK\x03\x04":
        raise ValueError(f"{entry.filename}: malformed local ZIP header")
    file.seek(name_size + extra_size, 1)
    payload = file.read(entry.compress_size)
    if len(payload) != entry.compress_size:
        raise ValueError(f"{entry.filename}: truncated compressed payload")
    return entry.compress_type, payload


def compare_parts(original, rewritten):
    with (
        original.open("rb") as left_file, rewritten.open("rb") as right_file,
        ZipFile(original) as left, ZipFile(rewritten) as right,
    ):
        left_names = left.namelist()
        right_names = right.namelist()
        same(f"{rewritten.name}: ZIP part names", sorted(left_names), sorted(right_names))
        if len(set(left_names)) != len(left_names):
            raise ValueError(f"{original}: duplicate ZIP entry names")
        for name in left_names:
            if left.read(name) != right.read(name):
                raise AssertionError(f"{rewritten.name}: decoded ZIP part changed: {name}")
            if compressed(left_file, left.getinfo(name)) != compressed(right_file, right.getinfo(name)):
                raise AssertionError(f"{rewritten.name}: compressed ZIP part changed: {name}")


def validate(driver, source, output):
    expected = snapshot(source)
    same(f"{source.name}: Roc and Python readers", expected, roc_snapshot(driver, source))
    written = {}
    for command in ("repack", "repack-stream"):
        target = output / f"{source.stem}.{command}.xlsx"
        run(driver, command, source, target)
        compare_parts(source, target)
        same(f"{target.name}: Roc after round trip", expected, roc_snapshot(driver, target))
        written[command] = target
    print(f"PASS {source.name}: reader, ZIP part preservation, both round trips", flush=True)
    return written


def convert(soffice, work, path, target_format, out):
    out.mkdir(exist_ok=True)
    target = out / f"{path.stem}.{target_format.split(':', 1)[0]}"
    report = run(
        soffice,
        f"-env:UserInstallation={(work / 'libreoffice-profile').as_uri()}",
        "--headless",
        "--convert-to", target_format, "--outdir", out, path,
    )
    if not target.is_file():
        raise RuntimeError(f"LibreOffice did not produce {target}\n{report}")
    return target


def csv_rows(path):
    with path.open(encoding="utf-8-sig", newline="") as stream:
        return list(csv.reader(stream))


def calc_data(path):
    # Ignore storage differences such as numeric spellings and style indexes
    # when comparing semantically identical output from different Calc builds.
    sheets = []
    for sheet in snapshot(path)["sheets"]:
        cells = {}
        for row in sheet["rows"]:
            for cell in row["cells"]:
                kind, value, formula = cell["kind"], cell["value"], cell["formula"]
                if kind == "blank" and formula is None:
                    continue
                if kind == "number":
                    value = float(value)
                formula_text = formula.get("text") if formula is not None else None
                cells[cell["reference"]] = (kind, value, formula_text)
        sheets.append((sheet["name"], cells))
    return sheets


def check_libreoffice(soffice, work, driver, created, rewritten):
    print(run(soffice, "--version").strip(), flush=True)
    source = ROOT / "oracle" / "calc-fixture.fods"
    calc_book = convert(soffice, work, source, "xlsx", work / "calc-created")
    same("LibreOffice writer against source data", CALC_INPUT, calc_data(calc_book))
    repacked = validate(driver, calc_book, rewritten)["repack-stream"]
    converted = work / "calc-verified"
    # Calc can change its own XLSX representation when it opens and resaves
    # the file (for example, logical constants can become TRUE()/FALSE()).
    # Compare what it reads from the original and repacked versions.
    calc_resaved = convert(soffice, work, calc_book, "xlsx", converted)
    repacked_resaved = convert(soffice, work, repacked, "xlsx", converted)
    same("LibreOffice reads its repacked workbook", calc_data(calc_resaved), calc_data(repacked_resaved))
    csv_filter = "csv:Text - txt - csv (StarCalc):44,34,76,1"
    same("LibreOffice reads the Roc-generated workbook", CREATED,
         csv_rows(convert(soffice, work, created, csv_filter, converted)))
    print("PASS LibreOffice reads Roc output and Roc reads LibreOffice output", flush=True)


def check(roc, soffice):
    with tempfile.TemporaryDirectory(prefix="roc-xlsx-oracle-") as directory:
        work = Path(directory).resolve()
        driver = work / ("oracle.exe" if sys.platform == "win32" else "oracle")
        run(roc, "build", "--opt=dev", f"--output={driver}", ROOT / "tests" / "oracle" / "main.roc")
        inputs = work / "inputs"
        corpus(inputs)
        created = inputs / "roc-created.xlsx"
        run(driver, "create", created)
        actual = snapshot(created)
        same("Roc writer against source data", CREATED,
             [[cell["value"] for cell in row["cells"]] for row in actual["sheets"][0]["rows"]])
        same("Roc writer emits only text cells", ["text"],
             sorted({cell["kind"] for row in actual["sheets"][0]["rows"] for cell in row["cells"]}))
        rewritten = work / "rewritten"
        rewritten.mkdir()
        for source in sorted(inputs.glob("*.xlsx")):
            validate(driver, source, rewritten)
        if soffice:
            check_libreoffice(soffice, work, driver, created, rewritten)
        else:
            print("SKIP LibreOffice interoperability (add --soffice PATH)", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--roc", default="roc", help="Roc executable")
    parser.add_argument("--soffice", help="LibreOffice executable")
    args = parser.parse_args()
    try:
        check(args.roc, args.soffice)
    except (AssertionError, OSError, RuntimeError, ValueError) as error:
        parser.exit(1, f"FAIL {error}\n")
