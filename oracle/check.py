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
CALC_INPUT = [["Item", "Quantity"], ["Notebook", "4"], ["Pencil", "5"]]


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
            case ["S", name, path, visibility]:
                rows = []
                sheets.append({"name": utf8(name), "path": utf8(path), "visibility": visibility, "rows": rows})
                cells = cell = None
            case ["R", number] if rows is not None:
                cells = []
                rows.append({"number": int(number), "cells": cells})
                cell = None
            case ["C", reference, column, style, kind, value, formula_kind, formula_text] if cells is not None:
                value = utf8(value)
                if kind == "blank":
                    value = None
                elif kind == "boolean":
                    value = {"true": True, "false": False}[value]
                formula = None
                if formula_kind == "formula":
                    formula = {"text": utf8(formula_text), "attributes": {}}
                elif formula_kind != "none":
                    raise ValueError(f"{workbook}: unknown formula kind {formula_kind!r}")
                cell = {
                    "reference": utf8(reference), "column": int(column), "style": int(style) if style else None,
                    "kind": kind, "value": value, "formula": formula,
                }
                cells.append(cell)
            case ["F", name, value] if cell is not None and cell["formula"] is not None:
                attrs = cell["formula"]["attributes"]
                decoded_name = utf8(name)
                if decoded_name in attrs:
                    raise ValueError(f"{workbook}: duplicate formula attribute {decoded_name!r}")
                attrs[decoded_name] = utf8(value)
            case _:
                raise ValueError(f"{workbook}: malformed or misplaced snapshot record {line!r}")
    return {"version": VERSION, "date_system": date_header[2:], "sheets": sheets}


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


def check_libreoffice(soffice, work, driver, created, rewritten):
    print(run(soffice, "--version").strip(), flush=True)
    sources = work / "calc-source"
    sources.mkdir()
    csv_source = sources / "calc.csv"
    with csv_source.open("w", newline="", encoding="utf-8") as stream:
        csv.writer(stream).writerows(CALC_INPUT)
    calc_book = convert(soffice, work, csv_source, "xlsx", work / "calc-created")
    calc_snapshot = snapshot(calc_book)
    actual = [[str(cell["value"]) for cell in row["cells"]] for row in calc_snapshot["sheets"][0]["rows"]]
    same("LibreOffice writer against source data", CALC_INPUT, actual)
    repacked = validate(driver, calc_book, rewritten)["repack-stream"]
    csv_filter = "csv:Text - txt - csv (StarCalc):44,34,76,1"
    converted = work / "calc-verified"
    same("LibreOffice reads its repacked workbook", CALC_INPUT,
         csv_rows(convert(soffice, work, repacked, csv_filter, converted)))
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
