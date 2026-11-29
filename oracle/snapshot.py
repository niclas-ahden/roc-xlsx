"""Produce the roc-xlsx-snapshot/3 projection with Python ZIP and ElementTree.

The projection includes worksheets in workbook order, sparse rows and cells,
each cell's style (its cellXfs index and resolved number format), typed
values including cached results, and typed formulas. Numeric and ISO date
values keep their OOXML spelling. A number whose format is a date-time format
is a datetime, projected with its serial, the workbook's date system and its
calendar parts (ECMA-376 Part 1, 18.17.4). A formula attribute or type outside
the formula model, an xf index outside cellXfs, and rows or cells out of
order are errors rather than omissions.
Run python3 oracle/snapshot.py WORKBOOK to print the projection as JSON.
"""

import argparse
from datetime import date
import json
import math
import posixpath
import re
from pathlib import Path
from xml.etree import ElementTree as ET
from zipfile import ZipFile

from make_fixtures import OFFICE, PACKAGE, SHEET, STRICT_OFFICE, STRICT_SHEET

VERSION = "roc-xlsx-snapshot/3"
ASCII_LOWER = str.maketrans("ABCDEFGHIJKLMNOPQRSTUVWXYZ", "abcdefghijklmnopqrstuvwxyz")
RELATIONSHIP = f"{{{PACKAGE}}}Relationship"
ESCAPE = re.compile(r"_x([0-9a-fA-F]{4})_")
CELL_REFERENCE = re.compile(r"([A-Z]+)([1-9][0-9]*)")
RANGE = re.compile(r"[A-Z]+[1-9][0-9]*(?::[A-Z]+[1-9][0-9]*)?")
# Calculation hints are outside the formula model, so they are accepted and
# not projected.
FORMULA_ATTRIBUTES = {"t", "ref", "si", "r1", "r2", "dt2D", "dtr", "del1", "del2", "ca", "aca", "bx"}
# ECMA-376 Part 1, 18.8.30: the built-in formats whose codes the standard fixes.
BUILTIN_FORMATS = {
    0: "General", 1: "0", 2: "0.00", 3: "#,##0", 4: "#,##0.00",
    9: "0%", 10: "0.00%", 11: "0.00E+00", 12: "# ?/?", 13: "# ??/??",
    14: "mm-dd-yy", 15: "d-mmm-yy", 16: "d-mmm", 17: "mmm-yy",
    18: "h:mm AM/PM", 19: "h:mm:ss AM/PM", 20: "h:mm", 21: "h:mm:ss", 22: "m/d/yy h:mm",
    37: "#,##0 ;(#,##0)", 38: "#,##0 ;[Red](#,##0)",
    39: "#,##0.00;(#,##0.00)", 40: "#,##0.00;[Red](#,##0.00)",
    45: "mm:ss", 46: "[h]:mm:ss", 47: "mmss.0", 48: "##0.0E+0", 49: "@",
}
# Locale-dependent built-in ids without a fixed code that are date-time formats.
DATETIME_IDS = {*range(14, 23), *range(27, 37), 45, 47, *range(50, 59)}
GENERAL = {"code": "General"}
# xsd:double lexical space, after trimming XML whitespace.
DOUBLE = re.compile(r"[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?|[+-]?INF|NaN")
MS_PER_DAY = 86_400_000
# (epoch for day 0 when no 1900 adjustment applies, exclusive serial limit)
DATE_SYSTEMS = {"1900": (date(1899, 12, 30), 2958466), "1904": (date(1904, 1, 1), 2957004)}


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


MC = "http://schemas.openxmlformats.org/markup-compatibility/2006"


def compatible(element):
    """Children with each mc:AlternateContent replaced by its Fallback's
    children (ECMA-376 Part 3, 10.2). This reader understands no namespace
    a Choice can require, so it always takes the Fallback, if any."""
    for child in element:
        if child.tag == f"{{{MC}}}AlternateContent":
            fallback = child.find(f"{{{MC}}}Fallback")
            if fallback is not None:
                yield from compatible(fallback)
        else:
            yield child


def children(element, ns, local):
    return [child for child in compatible(element) if child.tag == f"{{{ns['s']}}}{local}"]


def child(element, ns, local):
    found = children(element, ns, local)
    return found[0] if found else None


XML_SPACE = "{http://www.w3.org/XML/1998/namespace}space"


def text_of(node):
    """A t element's text. Without xml:space="preserve", leading and
    trailing XML whitespace is not part of it, as Excel reads it; escapes
    are decoded after."""
    raw = node.text or ""
    return decode_text(raw if node.get(XML_SPACE) == "preserve" else raw.strip(" \t\r\n"))


def rich_string(container, ns):
    # Reading only these child paths avoids expanding phonetic annotations.
    return "".join(
        text_of(node)
        for node in container.findall("s:t", ns) + container.findall("s:r/s:t", ns)
    )


def first_section(code):
    """Return the literal-free text and bracket tokens of a code's first section."""
    kept, brackets, index = [], [], 0
    while index < len(code):
        char = code[index]
        if char == ";":
            break
        if char == '"':
            end = code.find('"', index + 1)
            index = len(code) if end < 0 else end + 1
        elif char in "\\_*":
            index += 2
        elif char == "[":
            end = code.find("]", index + 1)
            brackets.append(code[index + 1:] if end < 0 else code[index + 1:end])
            index = len(code) if end < 0 else end + 1
        else:
            kept.append(char)
            index += 1
    return "".join(kept), brackets


def is_datetime(number_format):
    if "builtin" in number_format:
        return number_format["builtin"] in DATETIME_IDS
    text, brackets = first_section(number_format["code"])
    text = text.lower()
    # An elapsed-time bracket, such as [h] or [mmm], makes a duration.
    if any(token and token.lower() == token[0].lower() * len(token) and token[0].lower() in "hms" for token in brackets):
        return False
    return any(letter in text for letter in "dmyhs") or "am/pm" in text or "a/p" in text


def styles(archive, parts, rels):
    """Return the number format of each cellXfs entry."""
    targets = typed_targets(rels, "styles")
    if not targets:
        return [GENERAL]
    styles_path, = targets
    sheet, ns = xml(archive, parts[styles_path.translate(ASCII_LOWER)], "styleSheet")
    custom = {
        int(item.attrib["numFmtId"]): decode_text(item.attrib["formatCode"])
        for numFmts in sheet.findall("s:numFmts", ns)
        for item in children(numFmts, ns, "numFmt")
    }
    formats = []
    for xf in (xf for cellXfs in sheet.findall("s:cellXfs", ns) for xf in children(cellXfs, ns, "xf")):
        number = int(xf.get("numFmtId", "0"))
        code = custom.get(number, BUILTIN_FORMATS.get(number))
        formats.append({"builtin": number} if code is None else {"code": code})
    return formats or [GENERAL]


def date_parts(serial, system):
    """Calendar parts of a serial date-time (ECMA-376 Part 1, 18.17.4)."""
    epoch, limit = DATE_SYSTEMS[system]
    if not 0 <= serial < limit:
        return None
    days = math.floor(serial)
    ms = math.floor((serial - days) * MS_PER_DAY + 0.5)
    if ms == MS_PER_DAY:
        ms, days = 0, days + 1
    if system == "1900" and days < 61:
        # Day 0 is January 0 and day 60 is the fictitious February 29, 1900.
        day = {0: "1900-01-00", 60: "1900-02-29"}.get(days)
        if day is None:
            day = date.fromordinal(date(1899, 12, 31).toordinal() + days).isoformat()
    else:
        ordinal = epoch.toordinal() + days
        # Rounding can carry the last valid day past 9999-12-31, out of range.
        if ordinal > date.max.toordinal():
            return None
        day = date.fromordinal(ordinal).isoformat()
    seconds, millis = divmod(ms, 1000)
    minutes, second = divmod(seconds, 60)
    hour, minute = divmod(minutes, 60)
    return f"{day}T{hour:02}:{minute:02}:{second:02}.{millis:03}"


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


def cell_value(cell, shared, ns, number_format, system):
    kind = cell.get("t", "n")
    v = child(cell, ns, "v")
    value = None if v is None else (v.text or "")
    if kind == "inlineStr":
        inline = child(cell, ns, "is")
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
    if kind == "n" and is_datetime(number_format):
        if not DOUBLE.fullmatch(value):
            raise ValueError(f"not a numeric cell value: {value!r}")
        return "datetime", {"serial": value, "system": system, "parts": date_parts(float(value), system)}
    if kind == "e":
        # An error code is an ST_Xstring, escaped as cell text is.
        return "error", decode_text(value)
    return {"n": "number", "d": "isodate"}[kind], value


def formula(f):
    if f is None:
        return None
    if unknown := set(f.attrib) - FORMULA_ATTRIBUTES:
        raise ValueError(f"formula attributes outside the model: {sorted(unknown)}")
    # Formula text is an ST_Xstring, escaped as cell text is.
    text = decode_text(f.text or "")
    # ST_Ref and ST_CellRef are strings, as is the type enumeration, so
    # whitespace in them counts; xsd:unsignedInt and xsd:boolean collapse.
    def reference(name, pattern):
        value = f.attrib[name]
        if not pattern.fullmatch(value):
            raise ValueError(f"formula {name} is not an A1 reference: {value!r}")
        return value
    cell = lambda name: reference(name, CELL_REFERENCE)
    span = lambda name: reference(name, RANGE)
    flag = lambda name: f.get(name, "0").strip(" \t\r\n") in ("1", "true")
    match f.get("t", "normal"):
        case "normal":
            return {"kind": "formula", "text": text}
        case "shared":
            group = int(f.attrib["si"].strip(" \t\r\n"))
            if "ref" in f.attrib:
                return {"kind": "shared", "group": group, "text": text, "range": span("ref")}
            return {"kind": "shared", "group": group}
        case "array":
            return {"kind": "array", "text": text, "range": span("ref")}
        case "dataTable":
            # An input whose cell was deleted keeps its reference (del1, del2).
            first = {"cell": cell("r1"), "deleted": flag("del1")}
            if flag("dt2D"):
                inputs = {"row": first, "column": {"cell": cell("r2"), "deleted": flag("del2")}}
            else:
                inputs = {"row" if flag("dtr") else "column": first}
            return {"kind": "dataTable", "range": span("ref"), "input": inputs}
        case other:
            raise ValueError(f"formula type outside the model: {other!r}")


def rows(worksheet, shared, ns, formats, system):
    row_number = 0
    grids = worksheet.findall("s:sheetData", ns)
    if len(grids) != 1:
        raise ValueError("a worksheet has one sheetData, not inside alternate content")
    for row in children(grids[0], ns, "row"):
        previous_row = row_number
        row_number = int(row.get("r", row_number + 1))
        if row_number <= previous_row:
            raise ValueError(f"row {row_number} does not follow row {previous_row}")
        column = 0
        cells = []
        for cell in children(row, ns, "c"):
            reference = cell.get("r")
            if reference is None:
                column += 1
                reference = cell_reference(column, row_number)
            else:
                previous_column = column
                column = column_number(reference)
                if column <= previous_column:
                    raise ValueError(f"cell {reference} is out of column order")
            xf = int(cell.get("s", "0"))
            if not 0 <= xf < len(formats):
                raise ValueError(f"cell {reference}: style {xf} is outside cellXfs")
            kind, value = cell_value(cell, shared, ns, formats[xf], system)
            cells.append({
                "reference": reference, "column": column, "style": {"xf": xf, "format": formats[xf]},
                "kind": kind, "value": value, "formula": formula(child(cell, ns, "f")),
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
        formats = styles(archive, parts, rels)
        system = "1904" if use_1904 else "1900"
        sheets = []
        for sheet in workbook.findall("s:sheets/s:sheet", ns):
            rel_id = sheet.get(f"{{{OFFICE}}}id", sheet.get(f"{{{STRICT_OFFICE}}}id"))
            if rel_id is not None and not rel_id.strip(" \t\r\n"):
                # An empty id names no part. Excel writes one for a macro
                # module sheet and opens it as an empty worksheet.
                sheets.append({"name": decode_text(sheet.attrib["name"]), "visibility": sheet.get("state", "visible"), "rows": []})
                continue
            kind, part = rels[rel_id]
            if kind not in (f"{OFFICE}/worksheet", f"{STRICT_OFFICE}/worksheet"):
                continue
            part = parts[part.translate(ASCII_LOWER)]
            worksheet, sheet_ns = xml(archive, part, "worksheet")
            sheets.append({
                "name": decode_text(sheet.attrib["name"]), "visibility": sheet.get("state", "visible"),
                "rows": list(rows(worksheet, shared, sheet_ns, formats, system)),
            })
    return {"version": VERSION, "sheets": sheets}


def pretty(data):
    return json.dumps(data, indent=2, ensure_ascii=False) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workbook", type=Path)
    args = parser.parse_args()
    print(pretty(snapshot(args.workbook)), end="")
