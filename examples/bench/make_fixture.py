#!/usr/bin/env python3
"""Generate a deterministic XLSX workload using only the Python standard library."""

import argparse
from pathlib import Path
from xml.sax.saxutils import quoteattr
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile, ZipInfo


PACKAGE_REL = "http://schemas.openxmlformats.org/package/2006/relationships"
OFFICE_REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
SPREADSHEET = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
CONTENT_TYPES = "http://schemas.openxmlformats.org/package/2006/content-types"
CONTENT_PREFIX = "application/vnd.openxmlformats-officedocument.spreadsheetml"
XML_DECL = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
SHARED_TEXTS = ["North", "South", "East", "West"]
CUSTOM_FORMATS = 200
DEFAULT_ROWS = {"mixed": 50_000, "wide": 256, "shared": 250_000, "sparse": 400_000, "values": 50_000, "formats": CUSTOM_FORMATS}
COLUMNS = {"mixed": 5, "wide": 1_024, "shared": 1, "sparse": 1, "values": 3, "formats": 1}


def member(name):
    info = ZipInfo(name)
    info.compress_type = ZIP_DEFLATED
    return info


def write_xml(archive, name, body):
    archive.writestr(member(name), XML_DECL + body)


def relationships(entries):
    children = "".join(
        f'<Relationship Id="{id_}" Type="{OFFICE_REL}/{kind}" Target="{target}"/>'
        for id_, kind, target in entries
    )
    return f'<Relationships xmlns="{PACKAGE_REL}">{children}</Relationships>'


def column_name(column):
    name = ""
    while column:
        column, digit = divmod(column - 1, 26)
        name = chr(ord("A") + digit) + name
    return name


def sheet_rows(shape, rows):
    columns = [column_name(column) for column in range(1, COLUMNS[shape] + 1)]
    for row in range(1, rows + 1):
        if shape == "sparse":
            yield f'<row r="{row}"/>'
            continue
        if shape == "mixed":
            cells = (
                f'<c r="A{row}"><v>{row}</v></c>'
                f'<c r="C{row}" t="s"><v>{row % len(SHARED_TEXTS)}</v></c>'
                f'<c r="D{row}" t="inlineStr"><is><t>Order &amp; stock {row}</t></is></c>'
                f'<c r="E{row}" t="b"><v>{row % 2}</v></c>'
                f'<c r="F{row}"><f>A{row}*2</f><v>{row * 2}</v></c>'
            )
        elif shape == "shared":
            cells = f'<c r="A{row}" t="s"><v>{rows - row}</v></c>'
        elif shape == "values":
            cells = (
                f'<c r="A{row}"><v>{row}</v></c>'
                f'<c r="B{row}"><v>-0.125</v></c>'
                f'<c r="C{row}" s="1"><v>{45_000 + row % 365}.5</v></c>'
            )
        elif shape == "formats":
            style = (row - 1) % CUSTOM_FORMATS + 1
            cells = f'<c r="A{row}" s="{style}"><v>{row}.5</v></c>'
        else:
            cells = "".join(
                f'<c r="{column}{row}" t="s"><v>{index % len(SHARED_TEXTS)}</v></c>'
                if index % 2 else f'<c r="{column}{row}"><v>{index}</v></c>'
                for index, column in enumerate(columns)
            )
        yield f'<row r="{row}">{cells}</row>'


def custom_styles():
    codes = []
    xfs = ['<xf numFmtId="0"/>']
    for index in range(CUSTOM_FORMATS):
        variant = index % 4
        prefix = ('[$-en-US]', '[Blue]', '[>1000]', '')[variant]
        places = '0.000' if variant == 0 else '0.00'
        suffix = (' "kg"', ' "period"', '', ' "m"')[variant]
        code = quoteattr(f'{prefix}{"#" * 88}{places}{suffix} "series {index}"')
        format_id = 164 + index
        codes.append(f'<numFmt numFmtId="{format_id}" formatCode={code}/>')
        xfs.append(f'<xf numFmtId="{format_id}" applyNumberFormat="1"/>')
    return (
        f'<numFmts count="{len(codes)}">{"".join(codes)}</numFmts>'
        f'<cellXfs count="{len(xfs)}">{"".join(xfs)}</cellXfs>'
    )


def write_fixture(path, rows, shape="mixed", opaque_mib=0, empty_parts=0):
    opaque_type = (
        '<Default Extension="bin" ContentType="application/octet-stream"/>'
        if opaque_mib or empty_parts else ""
    )
    has_styles = shape in ("values", "formats")
    styles_type = (
        f'<Override PartName="/xl/styles.xml" ContentType="{CONTENT_PREFIX}.styles+xml"/>'
        if has_styles else ""
    )
    with ZipFile(path, "w") as archive:
        write_xml(
            archive,
            "[Content_Types].xml",
            f'<Types xmlns="{CONTENT_TYPES}">'
            '<Default Extension="rels" '
            'ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            f'{opaque_type}'
            f'<Override PartName="/xl/workbook.xml" ContentType="{CONTENT_PREFIX}.sheet.main+xml"/>'
            f'<Override PartName="/xl/worksheets/sheet1.xml" ContentType="{CONTENT_PREFIX}.worksheet+xml"/>'
            f'<Override PartName="/xl/sharedStrings.xml" ContentType="{CONTENT_PREFIX}.sharedStrings+xml"/>'
            f'{styles_type}'
            '</Types>',
        )
        write_xml(
            archive,
            "_rels/.rels",
            relationships([("rId1", "officeDocument", "xl/workbook.xml")]),
        )
        write_xml(
            archive,
            "xl/workbook.xml",
            f'<workbook xmlns="{SPREADSHEET}" xmlns:r="{OFFICE_REL}">'
            '<sheets><sheet name="Benchmark" sheetId="1" r:id="rId1"/></sheets>'
            '</workbook>',
        )
        sheet_relationships = [
            ("rId1", "worksheet", "worksheets/sheet1.xml"),
            ("rId2", "sharedStrings", "sharedStrings.xml"),
        ]
        if has_styles:
            sheet_relationships.append(("rId3", "styles", "styles.xml"))
            style_entries = (
                '<cellXfs count="2"><xf numFmtId="0"/><xf numFmtId="14"/></cellXfs>'
                if shape == "values" else custom_styles()
            )
            write_xml(
                archive,
                "xl/styles.xml",
                f'<styleSheet xmlns="{SPREADSHEET}">{style_entries}</styleSheet>',
            )
        write_xml(
            archive,
            "xl/_rels/workbook.xml.rels",
            relationships(sheet_relationships),
        )
        if shape == "shared":
            string_count = references = rows
            strings = (f"Northwest Regional Depot {index:06}" for index in range(rows))
        elif shape in ("sparse", "values", "formats"):
            string_count = references = 0
            strings = iter(())
        else:
            string_count = len(SHARED_TEXTS)
            references = rows * (COLUMNS[shape] // 2 if shape == "wide" else 1)
            strings = iter(SHARED_TEXTS)
        with archive.open(member("xl/sharedStrings.xml"), "w") as table:
            table.write(
                (XML_DECL + f'<sst xmlns="{SPREADSHEET}" count="{references}" '
                 f'uniqueCount="{string_count}">').encode()
            )
            for value in strings:
                table.write(f"<si><t>{value}</t></si>".encode())
            table.write(b"</sst>")

        last_column = "F" if shape == "mixed" else column_name(COLUMNS[shape])
        with archive.open(member("xl/worksheets/sheet1.xml"), "w") as sheet:
            sheet.write(
                (
                    XML_DECL
                    + f'<worksheet xmlns="{SPREADSHEET}">'
                    + f'<dimension ref="A1:{last_column}{rows}"/><sheetData>'
                ).encode()
            )
            for row in sheet_rows(shape, rows):
                sheet.write(row.encode())
            sheet.write(b"</sheetData></worksheet>")

        if opaque_mib:
            info = ZipInfo("xl/media/opaque.bin")
            info.compress_type = ZIP_STORED
            block = bytes(range(256)) * 4096
            info.file_size = opaque_mib * len(block)
            with archive.open(info, "w") as opaque:
                for _ in range(opaque_mib):
                    opaque.write(block)
        for index in range(empty_parts):
            archive.writestr(ZipInfo(f"xl/media/data{index:05d}.bin"), b"")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--shape", choices=DEFAULT_ROWS, default="mixed")
    parser.add_argument("--rows", type=int)
    parser.add_argument(
        "--opaque-mib", type=int, default=0,
        help="size in MiB of an optional uncompressed binary part",
    )
    parser.add_argument(
        "--empty-parts", type=int, default=0,
        help="number of additional empty binary parts",
    )
    args = parser.parse_args()
    rows = DEFAULT_ROWS[args.shape] if args.rows is None else args.rows
    if not 1 <= rows <= 1_048_576:
        parser.error("--rows must be between 1 and 1048576")
    if args.opaque_mib < 0:
        parser.error("--opaque-mib must be nonnegative")
    if args.empty_parts < 0:
        parser.error("--empty-parts must be nonnegative")
    write_fixture(args.output, rows, args.shape, args.opaque_mib, args.empty_parts)


if __name__ == "__main__":
    main()
