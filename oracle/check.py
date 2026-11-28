"""Compare Roc XLSX snapshots with an independent ZIP/XML reader and LibreOffice.

Run from any working directory. Add --soffice PATH to exercise both the read
and write sides with LibreOffice Calc. The harness builds the Roc driver once.
"""

import argparse
import csv
from datetime import datetime
import difflib
import json
import posixpath
import re
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
from xml.etree import ElementTree as ET
from zipfile import ZipFile

from make_fixtures import corpus
from snapshot import VERSION, cell_reference, children, column_number, is_datetime, pretty, snapshot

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
# Independently known content of the Roc driver's second created sheet:
# reference, kind, then the value, or for a date-time its system and parts.
TYPED = [
    ("A1", "text", "Kind"), ("B1", "text", "Value"),
    ("A2", "text", "integer"), ("B2", "number", 95.0),
    ("A3", "text", "decimal"), ("B3", "number", 0.1),
    ("A4", "text", "small"), ("B4", "number", -6.25e-7),
    ("A5", "text", "boolean"), ("B5", "boolean", True),
    ("A6", "text", "error"), ("B6", "error", "#DIV/0!"),
    ("A7", "text", "date"), ("B7", "datetime", ("1900", "2025-02-03T00:00:00.000")),
    ("A8", "text", "date and time"), ("B8", "datetime", ("1900", "2025-02-03T12:45:30.250")),
    ("A9", "text", "leap day 1900"), ("B9", "datetime", ("1900", "1900-02-29T00:00:00.000")),
    ("A10", "text", "iso date"), ("B10", "isodate", "2025-02-03T12:45:00"),
    ("A11", "text", "blank then text"), ("C11", "text", "after"),
]
# Parts an edit may change; every other part keeps its stored bytes.
EDITED_KINDS = ("worksheet", "officeDocument", "calcChain")
SHEET_DATA = re.compile(r"<(?:[A-Za-z_][\w.-]*:)?dimension\b[^>]*?(?:/>|>.*?</(?:[A-Za-z_][\w.-]*:)?dimension>)|<((?:[A-Za-z_][\w.-]*:)?)sheetData\b(?:[^>]*?/>|[^>]*>.*?</\1sheetData>)", re.S)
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
            case ["C", reference, column, xf, number_format, kind, value] if cells is not None:
                value = roc_value(workbook, kind, utf8(value))
                cell = {
                    "reference": utf8(reference), "column": int(column),
                    "style": {"xf": int(xf), "format": roc_format(workbook, number_format)},
                    "kind": kind, "value": value, "formula": None,
                }
                cells.append(cell)
            case ["F", *fields] if cell is not None and cell["formula"] is None:
                cell["formula"] = roc_formula(workbook, fields)
            case _:
                raise ValueError(f"{workbook}: malformed or misplaced snapshot record {line!r}")
    return {"version": VERSION, "sheets": sheets}


def roc_format(workbook, field):
    match field.split(":", 1):
        case ["code", code]:
            return {"code": utf8(code)}
        case ["builtin", number] if number.isdigit():
            return {"builtin": int(number)}
    raise ValueError(f"{workbook}: malformed number format {field!r}")


def roc_value(workbook, kind, value):
    match kind:
        case "blank":
            return None
        case "boolean":
            return {"true": True, "false": False}[value]
        case "datetime":
            match value.split(" "):
                case [serial, ("1900" | "1904") as system, parts]:
                    return {"serial": serial, "system": system, "parts": None if parts == "none" else parts}
            raise ValueError(f"{workbook}: malformed datetime value {value!r}")
    return value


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
        case ["dataTable", cells, *inputs] if inputs and len(inputs) % 3 == 0:
            named = {
                name: {"cell": utf8(cell), "deleted": {"0": False, "1": True}[deleted]}
                for name, cell, deleted in zip(inputs[::3], inputs[1::3], inputs[2::3])
            }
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


def edited_parts(path):
    """Map each part an edit may rewrite to its kind: the worksheets, the
    workbook part and its relationships, the calculation chain, and the
    content types."""
    with ZipFile(path) as archive:
        names = {name.lower(): name for name in archive.namelist()}
        edited = {"[content_types].xml": "contentTypes"}
        for name in archive.namelist():
            if not name.lower().endswith(".rels"):
                continue
            source_folder = posixpath.dirname(posixpath.dirname(name))
            for rel in ET.fromstring(archive.read(name)):
                kind = rel.get("Type", "").rsplit("/", 1)[-1]
                if kind not in EDITED_KINDS or rel.get("TargetMode") == "External":
                    continue
                target = rel.get("Target", "").strip(" \t\r\n")
                part = target.lstrip("/") if target.startswith("/") else posixpath.normpath(posixpath.join(source_folder, target))
                edited[part.lower()] = kind
                if kind == "officeDocument":
                    rels = posixpath.join(posixpath.dirname(part), "_rels", posixpath.basename(part) + ".rels")
                    edited[rels.lower()] = "relationships"
        return {names[name]: kind for name, kind in edited.items() if name in names}


def outside_rows(xml):
    """A worksheet's text without its declaration, dimension and rows."""
    text = xml.decode("utf-16") if xml[:2] in (b"\xff\xfe", b"\xfe\xff") else xml.decode("utf-8")
    return re.sub(r"^\ufeff?<\?xml[^>]*\?>", "", SHEET_DATA.sub("", text))


def row_attributes(xml):
    """Each row's attributes but its number and column span hint, by number,
    for the rows a reader sees: those of each AlternateContent's Fallback."""
    rows, number = {}, 0
    root = ET.fromstring(xml)
    ns = {"s": root.tag[1:].split("}")[0]}
    for grid in root.findall("s:sheetData", ns):
        for row in children(grid, ns, "row"):
            number = int(row.get("r", number + 1))
            rows[number] = {key: value for key, value in row.attrib.items() if key not in ("r", "spans")}
    return rows


def cell_attributes(xml):
    """Each cell's attributes but r, s and t, by row and column, for the
    cells a reader sees. A rewrite writes every cell back unchanged."""
    cells, number = {}, 0
    root = ET.fromstring(xml)
    ns = {"s": root.tag[1:].split("}")[0]}
    for grid in root.findall("s:sheetData", ns):
        for row in children(grid, ns, "row"):
            number, column = int(row.get("r", number + 1)), 0
            for cell in children(row, ns, "c"):
                reference = cell.get("r")
                column = column + 1 if reference is None else column_number(reference)
                cells[(number, column)] = {key: value for key, value in cell.attrib.items() if key not in ("r", "s", "t")}
    return cells


def compare_edit(original, rewritten):
    """Parts outside an edit keep their stored bytes, worksheets keep all
    but their rows and dimension, the calculation chain is dropped, and the
    workbook asks for a full calculation on load."""
    edited = edited_parts(original)
    with (
        original.open("rb") as left_file, rewritten.open("rb") as right_file,
        ZipFile(original) as left, ZipFile(rewritten) as right,
    ):
        kept = set(right.namelist())
        for name in left.namelist():
            kind = edited.get(name)
            if kind is None:
                if name not in kept or compressed(left_file, left.getinfo(name)) != compressed(right_file, right.getinfo(name)):
                    raise AssertionError(f"{rewritten.name}: an edit changed a part it does not own: {name}")
            elif kind == "calcChain":
                if name in kept:
                    raise AssertionError(f"{rewritten.name}: an edit kept the calculation chain {name}")
            elif kind == "worksheet":
                if outside_rows(left.read(name)) != outside_rows(right.read(name)):
                    raise AssertionError(f"{rewritten.name}: an edit changed a worksheet outside its rows: {name}")
                if row_attributes(left.read(name)) != row_attributes(right.read(name)):
                    raise AssertionError(f"{rewritten.name}: an edit changed the attributes of a row: {name}")
                if cell_attributes(left.read(name)) != cell_attributes(right.read(name)):
                    raise AssertionError(f"{rewritten.name}: an edit changed the attributes of an unchanged cell: {name}")
                if any(child.tag.endswith("}dimension") for child in ET.fromstring(right.read(name))):
                    raise AssertionError(f"{rewritten.name}: an edit kept a dimension that no longer describes the rows: {name}")
            elif kind == "officeDocument":
                workbook = ET.fromstring(right.read(name))
                calc = [child for child in workbook if child.tag.endswith("}calcPr")]
                if len(calc) != 1 or calc[0].get("fullCalcOnLoad", "").strip() not in ("1", "true"):
                    raise AssertionError(f"{rewritten.name}: an edited workbook does not ask for recalculation")


def unsigned(projection):
    """The projection as a rewrite writes it: a number's leading plus sign,
    which Excel refuses, is dropped, leaving its value."""
    copy = json.loads(json.dumps(projection))
    for sheet in copy["sheets"]:
        for row in sheet["rows"]:
            for cell in row["cells"]:
                if cell["kind"] == "number":
                    cell["value"] = cell["value"].removeprefix("+")
                elif cell["kind"] == "datetime":
                    cell["value"]["serial"] = cell["value"]["serial"].removeprefix("+")
    return copy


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
    target = output / f"{source.stem}.rewrite.xlsx"
    run(driver, "rewrite", source, target)
    compare_edit(source, target)
    rewritten = unsigned(expected)
    same(f"{target.name}: Python after rewriting every sheet's rows", rewritten, snapshot(target))
    same(f"{target.name}: Roc after rewriting every sheet's rows", rewritten, roc_snapshot(driver, target))
    written["rewrite"] = target
    print(f"PASS {source.name}: reader, ZIP part preservation, both round trips, row rewrite", flush=True)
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
    # Ignore storage differences such as numeric spellings and styles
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
                elif kind == "datetime":
                    value = float(value["serial"])
                formula_text = formula.get("text") if formula is not None else None
                cells[cell["reference"]] = (kind, value, formula_text)
        sheets.append((sheet["name"], cells))
    return sheets


def typed_cells(sheet):
    cells = []
    for row in sheet["rows"]:
        for cell in row["cells"]:
            kind, value = cell["kind"], cell["value"]
            if kind == "number":
                value = float(value)
            elif kind == "datetime":
                if cell["style"]["format"] != {"code": "yyyy-mm-dd" if value["parts"].endswith("T00:00:00.000") else "yyyy-mm-dd hh:mm:ss"}:
                    raise AssertionError(f"{cell['reference']}: unexpected date format {cell['style']}")
                value = (value["system"], value["parts"])
            cells.append((cell["reference"], kind, value))
    return cells


def calc_meaning(projection):
    """What each cell of the Typed sheet means, as Calc keeps it: a number
    to 15 significant digits (dates included, as serials), an ISO date as
    its 1900-system serial, and no formula behind a constant. Calc resaves
    booleans as TRUE()/FALSE() and errors as formulas."""
    typed = next(sheet for sheet in projection["sheets"] if sheet["name"] == "Typed")
    cells = {}
    for row in typed["rows"]:
        for cell in row["cells"]:
            kind, value = cell["kind"], cell["value"]
            if kind == "number":
                kind, value = "number", float(f"{float(value):.15g}")
            elif kind == "datetime":
                kind, value = "number", float(f"{float(value['serial']):.15g}")
            elif kind == "isodate":
                moment = datetime.fromisoformat(value)
                kind, value = "number", float(f"{(moment - datetime(1899, 12, 30)).total_seconds() / 86400:.15g}")
            cells[cell["reference"]] = (kind, value)
    return cells


def check_libreoffice(soffice, work, driver, created, rewritten):
    print(run(soffice, "--version").strip(), flush=True)
    source = ROOT / "oracle" / "calc-fixture.fods"
    calc_book = convert(soffice, work, source, "xlsx", work / "calc-created")
    same("LibreOffice writer against source data", CALC_INPUT, calc_data(calc_book))
    validate_written = validate(driver, calc_book, rewritten)
    repacked = validate_written["repack-stream"]
    converted = work / "calc-verified"
    # Calc can change its own XLSX representation when it opens and resaves
    # the file (for example, logical constants can become TRUE()/FALSE()).
    # Compare what it reads from the original and repacked versions.
    calc_resaved = convert(soffice, work, calc_book, "xlsx", converted)
    repacked_resaved = convert(soffice, work, repacked, "xlsx", converted)
    same("LibreOffice reads its repacked workbook", calc_data(calc_resaved), calc_data(repacked_resaved))
    rewritten_resaved = convert(soffice, work, validate_written["rewrite"], "xlsx", work / "calc-rewritten")
    same("LibreOffice reads its workbook after Roc rewrites every row", calc_data(calc_resaved), calc_data(rewritten_resaved))
    created_resaved = convert(soffice, work, created, "xlsx", work / "created-verified")
    same("LibreOffice reads every Roc-written value", calc_meaning(snapshot(created)), calc_meaning(snapshot(created_resaved)))
    csv_filter = "csv:Text - txt - csv (StarCalc):44,34,76,1"
    same("LibreOffice reads the Roc-generated workbook", CREATED,
         csv_rows(convert(soffice, work, created, csv_filter, converted)))
    print("PASS LibreOffice reads Roc output and Roc reads LibreOffice output", flush=True)


# Fixtures valid under the standard that Excel refuses to open: schema-valid
# spellings of row numbers and numbers, colons in part names, and ZIP data
# descriptors with ZIP64 local headers. Their row rewrites are checked.
EXCEL_REFUSES = {"lexical.xlsx", "opc-targets.xlsx", "streamed-zip64.xlsx", "opc-targets.rewrite.xlsx"}
RANGE_ROW = re.compile(r"[0-9]+$")
EXCEL_CONTAINER = Path.home() / "Library" / "Containers" / "com.microsoft.Excel" / "Data"
EXCEL_RESAVE = """
on run argv
    with timeout of 60 seconds
        tell application "Microsoft Excel"
            set display alerts to false
            open (POSIX file (item 1 of argv))
            set wb to active workbook
            -- A file Excel refuses leaves no workbook, or another one, active;
            -- never save that one.
            if wb is missing value then error "Excel did not open " & (item 1 of argv)
            if (full name of wb) is not (item 1 of argv) then error "Excel did not open " & (item 1 of argv)
            save workbook as wb filename (item 2 of argv) file format Excel XML file format
            close wb saving no
        end tell
    end timeout
end run
"""


def excel_meaning(projection):
    """What each cell means to Excel: numbers, dates included, to 15
    significant digits; an ISO date as the serial of its instant in the
    workbook's date system, a date-time where the cell's format is one;
    formula cells only as formulas, since Excel
    recalculates them; and no blank or empty-text cells, which Excel does
    not keep."""
    sheets = []
    for sheet in projection["sheets"]:
        cells = {}
        covered = covered_cells(sheet)
        system = next((cell["value"]["system"] for row in sheet["rows"] for cell in row["cells"] if cell["kind"] == "datetime"), "1900")
        for row in sheet["rows"]:
            for cell in row["cells"]:
                kind, value = cell["kind"], cell["value"]
                if cell["reference"] in covered:
                    continue
                if cell["formula"] is not None:
                    cells[cell["reference"]] = ("formula",)
                    continue
                # Excel saves a cell of empty text as no cell at all.
                if kind == "blank" or (kind == "text" and value == ""):
                    continue
                if kind == "number":
                    value = float(f"{float(value):.15g}")
                elif kind == "datetime":
                    value = float(f"{float(value['serial']):.15g}")
                elif kind == "isodate":
                    epoch = datetime(1899, 12, 30) if system == "1900" else datetime(1904, 1, 1)
                    kind = "datetime" if is_datetime(cell["style"]["format"]) else "number"
                    value = float(f"{(datetime.fromisoformat(value) - epoch).total_seconds() / 86400:.15g}")
                cells[cell["reference"]] = (kind, value)
        sheets.append((sheet["name"], sheet["visibility"], cells))
    return sheets


def covered_cells(sheet):
    """The cells an array formula or data table covers beyond its first,
    whose results Excel writes when it saves."""
    covered = set()
    for row in sheet["rows"]:
        for cell in row["cells"]:
            formula = cell["formula"]
            if formula is None or formula["kind"] not in ("array", "dataTable"):
                continue
            first, _, last = formula["range"].partition(":")
            last = last or first
            top, left = int(RANGE_ROW.search(first)[0]), column_number(first)
            bottom, right = int(RANGE_ROW.search(last)[0]), column_number(last)
            covered |= {cell_reference(column, number) for number in range(top, bottom + 1) for column in range(left, right + 1)}
            covered.discard(cell["reference"])
    return covered


def check_excel(files):
    """Excel opens each workbook and saves it; its save must mean what the
    workbook meant. A workbook Excel refuses leaves no save."""
    with tempfile.TemporaryDirectory(prefix="roc-xlsx-excel-", dir=EXCEL_CONTAINER) as directory:
        sandbox = Path(directory)
        script = sandbox / "resave.applescript"
        script.write_text(EXCEL_RESAVE)
        for source in files:
            if source.name in EXCEL_REFUSES:
                continue
            inside = sandbox / source.name
            inside.write_bytes(source.read_bytes())
            saved = sandbox / f"excel-{source.name}"
            subprocess.run(["osascript", script, inside, saved], capture_output=True, text=True, timeout=120)
            if not saved.is_file():
                raise AssertionError(f"Excel did not open {source.name}")
            same(f"{source.name}: Excel reads what the package reads", excel_meaning(snapshot(source)), excel_meaning(snapshot(saved)))
    print(f"PASS Excel reads {len([f for f in files if f.name not in EXCEL_REFUSES])} workbooks as the package does", flush=True)


def check(roc, soffice, excel):
    with tempfile.TemporaryDirectory(prefix="roc-xlsx-oracle-") as directory:
        work = Path(directory).resolve()
        driver = work / ("oracle.exe" if sys.platform == "win32" else "oracle")
        run(roc, "build", "--opt=dev", f"--output={driver}", ROOT / "tests" / "oracle" / "main.roc")
        inputs = work / "inputs"
        corpus(inputs)
        created = inputs / "roc-created.xlsx"
        run(driver, "create", created)
        actual = snapshot(created)
        same("Roc writer sheets", [("Text", "visible"), ("Typed", "visible")],
             [(sheet["name"], sheet["visibility"]) for sheet in actual["sheets"]])
        text, typed = actual["sheets"]
        same("Roc writer against source text", CREATED,
             [[cell["value"] for cell in row["cells"]] for row in text["rows"]])
        same("Roc writer emits only text cells on the text sheet", ["text"],
             sorted({cell["kind"] for row in text["rows"] for cell in row["cells"]}))
        same("Roc writer against source values", TYPED, typed_cells(typed))
        rewritten = work / "rewritten"
        rewritten.mkdir()
        for source in sorted(inputs.glob("*.xlsx")):
            validate(driver, source, rewritten)
        if excel:
            check_excel(sorted(inputs.glob("*.xlsx")) + sorted(rewritten.glob("*.rewrite.xlsx")))
        if soffice:
            check_libreoffice(soffice, work, driver, created, rewritten)
        else:
            print("SKIP LibreOffice interoperability (add --soffice PATH)", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--roc", default="roc", help="Roc executable")
    parser.add_argument("--soffice", help="LibreOffice executable")
    parser.add_argument("--excel", action="store_true", help="also have Microsoft Excel for Mac read every workbook")
    args = parser.parse_args()
    try:
        check(args.roc, args.soffice, args.excel)
    except (AssertionError, OSError, RuntimeError, ValueError) as error:
        parser.exit(1, f"FAIL {error}\n")
