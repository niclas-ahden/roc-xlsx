#!/usr/bin/env python3
"""Generate a deterministic XLSX workload using only the Python standard library."""

import argparse
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo


PACKAGE_REL = "http://schemas.openxmlformats.org/package/2006/relationships"
OFFICE_REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
SPREADSHEET = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
CONTENT_TYPES = "http://schemas.openxmlformats.org/package/2006/content-types"
CONTENT_PREFIX = "application/vnd.openxmlformats-officedocument.spreadsheetml"
XML_DECL = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
SHARED_TEXTS = ["North", "South", "East", "West"]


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


def write_fixture(path, rows):
    with ZipFile(path, "w") as archive:
        write_xml(
            archive,
            "[Content_Types].xml",
            f'<Types xmlns="{CONTENT_TYPES}">'
            '<Default Extension="rels" '
            'ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            f'<Override PartName="/xl/workbook.xml" ContentType="{CONTENT_PREFIX}.sheet.main+xml"/>'
            f'<Override PartName="/xl/worksheets/sheet1.xml" ContentType="{CONTENT_PREFIX}.worksheet+xml"/>'
            f'<Override PartName="/xl/sharedStrings.xml" ContentType="{CONTENT_PREFIX}.sharedStrings+xml"/>'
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
        write_xml(
            archive,
            "xl/_rels/workbook.xml.rels",
            relationships(
                [
                    ("rId1", "worksheet", "worksheets/sheet1.xml"),
                    ("rId2", "sharedStrings", "sharedStrings.xml"),
                ]
            ),
        )
        strings = "".join(f"<si><t>{value}</t></si>" for value in SHARED_TEXTS)
        write_xml(
            archive,
            "xl/sharedStrings.xml",
            f'<sst xmlns="{SPREADSHEET}" count="{rows}" uniqueCount="{len(SHARED_TEXTS)}">'
            f'{strings}</sst>',
        )

        with archive.open(member("xl/worksheets/sheet1.xml"), "w") as sheet:
            sheet.write(
                (
                    XML_DECL
                    + f'<worksheet xmlns="{SPREADSHEET}">'
                    + f'<dimension ref="A1:F{rows}"/><sheetData>'
                ).encode()
            )
            for row in range(1, rows + 1):
                sheet.write(
                    (
                        f'<row r="{row}"><c r="A{row}"><v>{row}</v></c>'
                        f'<c r="C{row}" t="s"><v>{row % len(SHARED_TEXTS)}</v></c>'
                        f'<c r="D{row}" t="inlineStr"><is><t>Order &amp; stock {row}</t></is></c>'
                        f'<c r="E{row}" t="b"><v>{row % 2}</v></c>'
                        f'<c r="F{row}"><f>A{row}*2</f><v>{row * 2}</v></c></row>'
                    ).encode()
                )
            sheet.write(b"</sheetData></worksheet>")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--rows", type=int, default=50_000)
    args = parser.parse_args()
    if not 1 <= args.rows <= 1_048_576:
        parser.error("--rows must be between 1 and 1048576")
    write_fixture(args.output, args.rows)


if __name__ == "__main__":
    main()
