"""Produce the roc-xlsx-snapshot/2 projection with Python ZIP and ElementTree.

The projection includes worksheets in workbook order, sparse rows and cells,
typed values including cached results, and typed formulas. Numeric and date
values keep their OOXML spelling. A formula attribute or type outside the
formula model is an error rather than an omission.
Run python3 oracle/snapshot.py WORKBOOK to print the projection as JSON.
"""

import argparse
import json
import posixpath
import re
from pathlib import Path
from xml.etree import ElementTree as ET
from zipfile import ZipFile

from make_fixtures import OFFICE, PACKAGE, SHEET, STRICT_OFFICE, STRICT_SHEET

VERSION = "roc-xlsx-snapshot/2"
ASCII_LOWER = str.maketrans("ABCDEFGHIJKLMNOPQRSTUVWXYZ", "abcdefghijklmnopqrstuvwxyz")
RELATIONSHIP = f"{{{PACKAGE}}}Relationship"
ESCAPE = re.compile(r"_x([0-9a-fA-F]{4})_")
CELL_REFERENCE = re.compile(r"([A-Z]+)([1-9][0-9]*)")
# Calculation hints and the deleted-input flags of data tables are outside
# the formula model, so they are accepted and not projected.
FORMULA_ATTRIBUTES = {"t", "ref", "si", "r1", "r2", "dt2D", "dtr", "del1", "del2", "ca", "aca", "bx"}


def resolve(source, target):
    return posixpath.normpath(posixpath.join(posixpath.dirname(source), target)).lstrip("/")


def relationships(archive, parts, source=""):
    folder, name = posixpath.split(source)
    rels_path = posixpath.join(folder, "_rels", f"{name}.rels")
    root = ET.fromstring(archive.read(parts[rels_path.translate(ASCII_LOWER)]))
    return {
        rel.attrib["Id"]: (rel.attrib["Type"], resolve(source, rel.attrib["Target"]))
        for rel in root.findall(RELATIONSHIP)
        if rel.get("TargetMode") != "External"
    }


def typed_targets(rels, name):
    return [
        target for kind, target in rels.values()
        if kind in (f"{OFFICE}/{name}", f"{STRICT_OFFICE}/{name}")
    ]


def xml(archive, part, root_name):
    node = ET.fromstring(archive.read(part))
    for ns in (SHEET, STRICT_SHEET):
        if node.tag == f"{{{ns}}}{root_name}":
            return node, {"s": ns}
    raise ValueError(f"{part}: expected a spreadsheet {root_name} element")


def decode_text(text):
    # A single regex pass preserves literal sequences introduced by _x005F_.
    unescaped = ESCAPE.sub(lambda match: chr(int(match[1], 16)), text)
    return unescaped.encode("utf-16-le", "surrogatepass").decode("utf-16-le")


def rich_string(container, ns):
    # Reading only these child paths avoids expanding phonetic annotations.
    return "".join(
        decode_text(node.text or "")
        for node in container.findall("s:t", ns) + container.findall("s:r/s:t", ns)
    )


def column_number(reference):
    match = CELL_REFERENCE.fullmatch(reference)
    if not match:
        raise ValueError(f"invalid cell reference: {reference!r}")
    number = 0
    for letter in match[1]:
        number = number * 26 + ord(letter) - ord("A") + 1
    return number


def cell_reference(column, row):
    letters = ""
    while column:
        column, remainder = divmod(column - 1, 26)
        letters = chr(ord("A") + remainder) + letters
    return f"{letters}{row}"


def cell_value(cell, shared, ns):
    kind = cell.get("t", "n")
    value = cell.findtext("s:v", namespaces=ns)
    if kind == "inlineStr":
        inline = cell.find("s:is", ns)
        return "text", rich_string(inline, ns) if inline is not None else ""
    if value is None:
        return "blank", None
    if kind == "str":
        return "text", decode_text(value)
    value = value.strip(" \t\r\n")
    if not value:
        return "blank", None
    if kind == "s":
        return "text", shared[int(value)]
    if kind == "b":
        return "boolean", {"1": True, "true": True, "0": False, "false": False}[value]
    return {"n": "number", "e": "error", "d": "date"}[kind], value


def formula(f):
    if f is None:
        return None
    if unknown := set(f.attrib) - FORMULA_ATTRIBUTES:
        raise ValueError(f"formula attributes outside the model: {sorted(unknown)}")
    text = f.text or ""
    attribute = lambda name: f.attrib[name].strip(" \t\r\n")
    flag = lambda name: f.get(name, "0").strip(" \t\r\n") in ("1", "true")
    match f.get("t", "normal").strip(" \t\r\n"):
        case "normal":
            return {"kind": "formula", "text": text}
        case "shared":
            group = int(attribute("si"))
            if "ref" in f.attrib:
                return {"kind": "shared", "group": group, "text": text, "range": attribute("ref")}
            return {"kind": "shared", "group": group}
        case "array":
            return {"kind": "array", "text": text, "range": attribute("ref")}
        case "dataTable":
            first = attribute("r1")
            if flag("dt2D"):
                inputs = {"row": first, "column": attribute("r2")}
            else:
                inputs = {"row" if flag("dtr") else "column": first}
            return {"kind": "dataTable", "range": attribute("ref"), "input": inputs}
        case other:
            raise ValueError(f"formula type outside the model: {other!r}")


def rows(worksheet, shared, ns):
    row_number = 0
    for row in worksheet.findall("s:sheetData/s:row", ns):
        row_number = int(row.get("r", row_number + 1))
        column = 0
        cells = []
        for cell in row.findall("s:c", ns):
            reference = cell.get("r")
            if reference is None:
                column += 1
                reference = cell_reference(column, row_number)
            else:
                column = column_number(reference)
            kind, value = cell_value(cell, shared, ns)
            cells.append({
                "reference": reference, "column": column, "style": int(cell.get("s", "0")),
                "kind": kind, "value": value, "formula": formula(cell.find("s:f", ns)),
            })
        yield {"number": row_number, "cells": cells}


def snapshot(path):
    with ZipFile(path) as archive:
        names = archive.namelist()
        parts = {name.translate(ASCII_LOWER): name for name in names}
        if len(parts) != len(names):
            raise ValueError(f"{path}: duplicate OPC part names")
        workbook_target, = typed_targets(relationships(archive, parts), "officeDocument")
        workbook_path = parts[workbook_target.translate(ASCII_LOWER)]
        workbook, ns = xml(archive, workbook_path, "workbook")
        properties = workbook.find("s:workbookPr", ns)
        use_1904 = properties is not None and properties.get("date1904", "").strip(" \t\r\n") in ("1", "true")
        rels = relationships(archive, parts, workbook_path)
        shared = []
        if targets := typed_targets(rels, "sharedStrings"):
            strings_path, = targets
            strings, strings_ns = xml(archive, parts[strings_path.translate(ASCII_LOWER)], "sst")
            shared = [rich_string(item, strings_ns) for item in strings.findall("s:si", strings_ns)]
        sheets = []
        for sheet in workbook.findall("s:sheets/s:sheet", ns):
            rel_id = sheet.get(f"{{{OFFICE}}}id") or sheet.attrib[f"{{{STRICT_OFFICE}}}id"]
            kind, part = rels[rel_id]
            if kind not in (f"{OFFICE}/worksheet", f"{STRICT_OFFICE}/worksheet"):
                continue
            part = parts[part.translate(ASCII_LOWER)]
            worksheet, sheet_ns = xml(archive, part, "worksheet")
            sheets.append({
                "name": decode_text(sheet.attrib["name"]), "visibility": sheet.get("state", "visible"),
                "rows": list(rows(worksheet, shared, sheet_ns)),
            })
    return {"version": VERSION, "date_system": "1904" if use_1904 else "1900", "sheets": sheets}


def pretty(data):
    return json.dumps(data, indent=2, ensure_ascii=False) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workbook", type=Path)
    args = parser.parse_args()
    print(pretty(snapshot(args.workbook)), end="")
