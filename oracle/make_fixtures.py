"""Generate the self-authored XLSX corpus with Python's standard library.

Run python3 oracle/make_fixtures.py OUTPUT_DIRECTORY to write the corpus.
No downloaded spreadsheets or Excel-generated XML are used.
"""

import argparse
from codecs import BOM_UTF16_BE, BOM_UTF16_LE
from io import BytesIO, UnsupportedOperation
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile, ZipInfo

XML = '<?xml version="1.0" encoding="UTF-8"?>'
PACKAGE = "http://schemas.openxmlformats.org/package/2006/relationships"
TYPES = "http://schemas.openxmlformats.org/package/2006/content-types"
SHEET = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
OFFICE = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
STRICT_SHEET = "http://purl.oclc.org/ooxml/spreadsheetml/main"
STRICT_OFFICE = "http://purl.oclc.org/ooxml/officeDocument/relationships"


def relationships(entries, office=OFFICE):
    return (
        f'{XML}<Relationships xmlns="{PACKAGE}">'
        + "".join(
            f'<Relationship Id="{key}" Type="{office}/{kind}" Target="{target}"{suffix}/>'
            for key, kind, target, suffix in entries
        )
        + "</Relationships>"
    )


def content_types(workbook, worksheets, strings=None, styles=None):
    prefix = "application/vnd.openxmlformats-officedocument.spreadsheetml."
    overrides = [(workbook, "sheet.main"), *((sheet, "worksheet") for sheet in worksheets)]
    if strings:
        overrides.append((strings, "sharedStrings"))
    if styles:
        overrides.append((styles, "styles"))
    return (
        f'{XML}<Types xmlns="{TYPES}">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Default Extension="bin" ContentType="application/octet-stream"/>'
        + "".join(f'<Override PartName="/{part}" ContentType="{prefix}{kind}+xml"/>' for part, kind in overrides)
        + "</Types>"
    )


def worksheet(rows, namespace=SHEET):
    return f'{XML}<worksheet xmlns="{namespace}"><sheetData>{rows}</sheetData></worksheet>'


def write_zip(path, entries):
    """Use stable timestamps and both supported ZIP compression methods."""
    with ZipFile(path, "w") as archive:
        for index, (name, data) in enumerate(entries.items()):
            info = ZipInfo(name, date_time=(2000, 1, 1, 0, 0, 0))
            info.compress_type = ZIP_STORED if index % 3 == 0 else ZIP_DEFLATED
            archive.writestr(info, data)


class NonSeekable(BytesIO):
    def seek(self, *args):
        raise UnsupportedOperation("stream has no seek")


def write_streamed_zip(path, entries):
    """Force data descriptors and ZIP64 local headers on a small archive."""
    sink = NonSeekable()
    with ZipFile(sink, "w", compression=ZIP_DEFLATED) as archive:
        for name, data in entries.items():
            info = ZipInfo(name, date_time=(2000, 1, 1, 0, 0, 0))
            info.compress_type = ZIP_DEFLATED
            with archive.open(info, "w", force_zip64=True) as entry:
                entry.write(data.encode("utf-8") if isinstance(data, str) else data)
    path.write_bytes(sink.getvalue())


def corpus(directory):
    directory.mkdir(parents=True, exist_ok=True)
    workbook = "custom/book.xml"
    data = "tabs/table.xml"
    empty = "tabs/empty.xml"
    strings = "tables/words.xml"
    styles = "tables/styles.xml"
    paths = {
        "[Content_Types].xml": content_types(workbook, [data, empty], strings, styles),
        "_rels/.rels": relationships([("root", "officeDocument", "custom/book.xml", "")]),
        workbook: f"""{XML}<s:workbook xmlns:s="{SHEET}" xmlns:link="{OFFICE}">
  <s:workbookPr date1904="  1  "/>
  <s:sheets>
    <s:sheet name="Data _x005F_x0041_ &amp; Dates" sheetId="31" link:id="data"/>
    <s:sheet name="Empty" sheetId="2" state="hidden" link:id="empty"/>
  </s:sheets>
</s:workbook>""",
        "custom/_rels/book.xml.rels": relationships([
            ("empty", "worksheet", "/tabs/empty.xml", ""),
            ("links", "externalLink", "https://example.invalid/book.xlsx", ' TargetMode="External"'),
            ("strings", "sharedStrings", "../tables/words.xml", ""),
            ("styles", "styles", "../tables/styles.xml", ""),
            ("data", "worksheet", "../tabs/./table.xml", ""),
        ]),
        strings: f"""{XML}<sst xmlns="{SHEET}" count="3" uniqueCount="2">
  <si><t xml:space="preserve">  Salam Ω  </t></si>
  <si><r><rPr><b/></rPr><t>East</t></r><r><t> &amp; West</t></r>
    <rPh sb="0" eb="4"><t>phonetic</t></rPh></si>
</sst>""",
        styles: f"""{XML}<styleSheet xmlns="{SHEET}">
  <fonts count="1"><font><name val="Calibri"/><sz val="11"/></font></fonts>
  <fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>
  <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
  <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
  <cellXfs count="2">
    <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
    <xf numFmtId="14" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
  </cellXfs>
  <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
</styleSheet>""",
        data: worksheet("""
  <row r="1">
    <c r="A1" t="s"><v>0</v></c>
    <c r="C1" t="inlineStr"><is><r><t>a&lt;b</t></r><r><t>🥝</t></r></is></c>
    <c r="E1" t="inlineStr"><is><t>carriage_x000D_return / _x005F_x0041_</t></is></c>
    <c r="F1" t="s"><v>1</v></c>
    <c r="G1" t="inlineStr"><is><t/></is></c>
    <c r="H1" t="inlineStr"><is><t>surrogate _xD83D__xDE80_</t></is></c>
  </row>
  <row r="3"/>
  <row r="7">
    <c r="A7"><v>-6.25E+3</v></c>
    <c r="B7" t="b"><v>1</v></c>
    <c r="C7" t="b"><v>0</v></c>
    <c r="D7" t="e"><v>#DIV/0!</v></c>
    <c r="E7" t="d"><v>2025-02-03T12:45:00</v></c>
    <c r="F7"><f>SUM(3,4)</f><v>7</v></c>
    <c r="G7" t="str"><f>&quot;abc&quot;</f><v>abc</v></c>
    <c r="H7"><f ca="1">NOW()</f><v/></c>
    <c r="I7" s="1"><v>1234</v></c>
    <c r="J7"><f t="shared" ref="J7:J8" si="0">B7+2</f><v>3</v></c>
    <c r="K7"><f t="array" ref=" K7:K8 ">A7:A8*2</f><v>-12500</v></c>
    <c r="L7"><f t="dataTable" ref="L7:L8" dt2D="0" dtr="1" r1="A1"/><v>1</v></c>
    <c r="M7"><f t="dataTable" ref="M7:N8" dt2D="true" r1="A1" r2="B1" aca="0"/><v>4</v></c>
    <c r="O7"><f t="dataTable" ref="O7:O8" r1="C1" del1="1"/></c>
    <c r="AA7" t="s"><v>1</v></c>
    <c r="XFD7"/>
  </row>
  <row>
    <c><v>1</v></c>
    <c r="C8" s="1"/>
    <c><v>2</v></c>
    <c r="J8"><f t="shared" si="0"/><v>2</v></c>
  </row>
  <row r=" +9 ">
    <c r="A9" s=" 1 "><v> +.50E+1 </v></c>
    <c r="B9" t="b"><f>TRUE()</f><v/></c>
    <c r="C9" t="e"><v> </v></c>
    <c r="D9" t="str"><f>&quot;&quot;</f><v/></c>
    <c r="E9" t="s"><v> +1 </v></c>
  </row>"""),
        empty: worksheet(""),
        "custom/opaque.bin": bytes(range(256)),
    }
    write_zip(directory / "relocated.xlsx", paths)

    strict_book = "xl/workbook.xml"
    strict_sheet = "xl/worksheets/sheet1.xml"
    strict = {
        "[Content_Types].xml": content_types(strict_book, [strict_sheet]),
        "_rels/.rels": relationships([("strict", "officeDocument", "/xl/workbook.xml", "")], STRICT_OFFICE),
        strict_book: (
            f'{XML}<workbook xmlns="{STRICT_SHEET}" xmlns:r="{STRICT_OFFICE}"><sheets>'
            '<sheet name="Strict" sheetId="1" r:id="sheet"/></sheets></workbook>'
        ),
        "xl/_rels/workbook.xml.rels": relationships(
            [("sheet", "worksheet", "worksheets/sheet1.xml", "")], STRICT_OFFICE
        ),
        strict_sheet: worksheet(
            '<row r="8"><c r="Z8" t="inlineStr"><is><t>Strict text</t></is></c></row>', STRICT_SHEET
        ),
    }
    write_zip(directory / "strict.xlsx", strict)
    write_streamed_zip(directory / "streamed-zip64.xlsx", strict)

    # Colons are allowed in absolute paths and after the first relative
    # segment. OPC resolves physical part names case-insensitively in ASCII.
    colon_book = "books/book:2026.xml"
    colon_sheet = "xl/worksheets/sheet:1.xml"
    opc_targets = {
        "[content_types].XML": content_types(colon_book, [colon_sheet]),
        "_rels/.rels": relationships([("root", "officeDocument", "Books/Book:2026.xml", "")], STRICT_OFFICE),
        colon_book: strict[strict_book],
        "books/_rels/book:2026.xml.rels": relationships(
            [("sheet", "worksheet", "/XL/Worksheets/Sheet:1.xml", "")], STRICT_OFFICE
        ),
        colon_sheet: strict[strict_sheet],
    }
    write_zip(directory / "opc-targets.xlsx", opc_targets)

    # Encode metadata in big-endian UTF-16 and the worksheet in little-endian
    # UTF-16. The explicit BOMs make these fixture bytes host-independent.
    utf16_book = "books/main.xml"
    utf16_sheet = "books/data.xml"
    workbook_xml = (
        f'{XML}<workbook xmlns="{SHEET}" xmlns:r="{OFFICE}"><sheets>'
        '<sheet name="Ångström" sheetId="1" r:id="tab"/></sheets></workbook>'
    )
    worksheet_xml = worksheet('<row r="1"><c r="A1" t="inlineStr"><is><t>零 🥝</t></is></c></row>')
    utf16 = {
        "[Content_Types].xml": content_types(utf16_book, [utf16_sheet]),
        "_rels/.rels": relationships([("book", "officeDocument", utf16_book, "")]),
        utf16_book: BOM_UTF16_BE + workbook_xml.replace('encoding="UTF-8"', 'encoding="UTF-16"').encode("utf-16-be"),
        "books/_rels/main.xml.rels": relationships([("tab", "worksheet", "data.xml", "")]),
        utf16_sheet: BOM_UTF16_LE + worksheet_xml.replace('encoding="UTF-8"', 'encoding="UTF-16"').encode("utf-16-le"),
    }
    write_zip(directory / "utf16.xlsx", utf16)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    corpus(args.output)
