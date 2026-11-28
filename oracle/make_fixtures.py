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


def content_types(workbook, worksheets, strings=None, styles=None, calc=None):
    prefix = "application/vnd.openxmlformats-officedocument.spreadsheetml."
    overrides = [(workbook, "sheet.main"), *((sheet, "worksheet") for sheet in worksheets)]
    if calc:
        overrides.append((calc, "calcChain"))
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


def stylesheet(number_formats, cell_formats):
    """A stylesheet with the font, fill, border and cell style format that
    Excel requires, though the schema does not."""
    return (
        f'{XML}<styleSheet xmlns="{SHEET}">'
        + (f'<numFmts count="{number_formats.count("<numFmt ")}">{number_formats}</numFmts>' if number_formats else "")
        + '<fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>'
        '<fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>'
        '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
        '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
        f'<cellXfs>{cell_formats}</cellXfs></styleSheet>'
    )


def xf(number_format):
    return f'<xf numFmtId="{number_format}" fontId="0" fillId="0" borderId="0" xfId="0"/>'


def worksheet(rows, namespace=SHEET, before="", after=""):
    return f'{XML}<worksheet xmlns="{namespace}">{before}<sheetData>{rows}</sheetData>{after}</worksheet>'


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
        "[Content_Types].xml": content_types(workbook, [data, empty], strings, styles, "custom/calcChain.xml"),
        "_rels/.rels": relationships([("root", "officeDocument", "custom/book.xml", "")]),
        workbook: f"""{XML}<s:workbook xmlns:s="{SHEET}" xmlns:link="{OFFICE}">
  <s:workbookPr date1904="1"/>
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
            ("calc", "calcChain", "calcChain.xml", ""),
        ]),
        # Cells change when rows are rewritten, so the chain goes then. Its i
        # is the sheetId of the data sheet.
        "custom/calcChain.xml": f'{XML}<calcChain xmlns="{SHEET}"><c r="F7" i="31"/><c r="J7"/></calcChain>',
        strings: f"""{XML}<sst xmlns="{SHEET}" count="3" uniqueCount="2">
  <si><t xml:space="preserve">  Salam Ω  </t></si>
  <si><r><rPr><b/></rPr><t>East</t></r><r><t> &amp; West</t></r>
    <rPh sb="0" eb="4"><t>phonetic</t></rPh></si>
</sst>""",
        styles: f"""{XML}<styleSheet xmlns="{SHEET}">
  <numFmts count="11">
    <numFmt numFmtId="164" formatCode="yyyy-mm-dd"/>
    <numFmt numFmtId="165" formatCode="[h]:mm:ss"/>
    <numFmt numFmtId="166" formatCode="0.00&quot; days&quot;"/>
    <numFmt numFmtId="167" formatCode="[$€-407]#,##0.00"/>
    <numFmt numFmtId="168" formatCode="&quot;Date: &quot;\\d yyyy"/>
    <numFmt numFmtId="169" formatCode="0\\d\\a\\y\\s"/>
    <numFmt numFmtId="170" formatCode="0.00;yyyy-mm-dd"/>
    <numFmt numFmtId="171" formatCode="_m0*h"/>
    <numFmt numFmtId="172" formatCode="[Blue][&lt;100]h:mm"/>
    <numFmt numFmtId="173" formatCode="[MM]:ss"/>
    <numFmt numFmtId="4" formatCode="dd/mm"/>
  </numFmts>
  <fonts count="1"><font><name val="Calibri"/><sz val="11"/></font></fonts>
  <fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>
  <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
  <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
  <cellXfs count="18">
    <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
    <xf numFmtId="14" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
"""
        + "".join(
            f'    <xf numFmtId="{number}" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>\n'
            for number in (164, 165, 166, 167, 168, 169, 170, 171, 172, 173, 4, 22, 46, 31, 200)
        )
        + """    <xf fontId="0" fillId="0" borderId="0" xfId="0"/>
  </cellXfs>
  <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
</styleSheet>""",
        data: worksheet("""
  <row r="1" spans="1:8" ht="24" customHeight="1">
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
    <c r="K7"><f t="array" ref="K7:K8">A7:A8*2</f><v>-12500</v></c>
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
  <row r="9">
    <c r="A9" s="1"><v> .50E+1 </v></c>
    <c r="B9" t="b"><f>TRUE()</f><v/></c>
    <c r="C9" t="e"><v> </v></c>
    <c r="D9" t="str"><f>&quot;&quot;</f><v/></c>
    <c r="E9" t="s"><v> +1 </v></c>
  </row>
  <row r="10">
    <c r="A10" s="2"><v>45000</v></c>
    <c r="B10" s="2"><v>45000.75</v></c>
    <c r="C10" s="3"><v>1.5</v></c>
    <c r="D10" s="4"><v>2.5</v></c>
    <c r="E10" s="5"><v>1234.5</v></c>
    <c r="F10" s="6"><v>0</v></c>
    <c r="G10" s="7"><v>3</v></c>
    <c r="H10" s="8"><v>100</v></c>
    <c r="I10" s="9"><v>7</v></c>
    <c r="J10" s="10"><v>0.25</v></c>
    <c r="K10" s="11"><v>0.0104166666666667</v></c>
    <c r="L10" s="12"><v>366</v></c>
    <c r="M10" s="13"><v>0.999999999</v></c>
    <c r="N10" s="14"><v>1.25</v></c>
    <c r="O10" s="15"><v>40000</v></c>
    <c r="P10" s="16"><v>1</v></c>
    <c r="Q10" s="17"><v>2</v></c>
  </row>
  <row r="12">
    <c r="B12" s="2"><v>-1</v></c>
    <c r="C12" s="13" t="n"><v> 4.5E1 </v></c>
    <c r="D12" s="13"><v>2957003.5</v></c>
    <c r="E12" s="13"><v>2957004</v></c>
    <c r="F12" s="2" t="s"><v>0</v></c>
    <c r="G12" s="2"/>
    <c r="H12" s="13"><f>A10+1</f><v>45001</v></c>
    <c r="I12" s="13" t="str"><f>TEXT(A10,&quot;yyyy&quot;)</f><v>2027</v></c>
    <c r="J12" s="2" t="d"><v>2025-02-03</v></c>
    <c r="K12" s="1"><v>-0.5</v></c>
  </row>""", before='<dimension ref="A1:XFD12"/><cols><col min="1" max="2" width="18" customWidth="1"/></cols>',
            after='<mergeCells count="1"><mergeCell ref="C3:D3"/></mergeCells>'),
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
            '<sheet name="Strict" sheetId="1" r:id="sheet"/></sheets><calcPr calcId="191029" fullCalcOnLoad="0"/></workbook>'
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

    # A 1900 workbook around the boundaries of ECMA-376 Part 1, 18.17.4.
    dates_book = "xl/workbook.xml"
    dates_sheet = "xl/worksheets/sheet1.xml"
    dates_styles = "xl/styles.xml"
    serials = [
        "0", "0.5", "1", "59", "60", "60.5", "61", "2958465.99999999", "2958466",
        "45000.9999999999", "59.99999999999", "1E-9",
    ]
    dates1900 = {
        "[Content_Types].xml": content_types(dates_book, [dates_sheet], styles=dates_styles),
        "_rels/.rels": relationships([("book", "officeDocument", dates_book, "")]),
        dates_book: (
            f'{XML}<workbook xmlns="{SHEET}" xmlns:r="{OFFICE}"><workbookPr date1904="false"/><sheets>'
            '<sheet name="Dates" sheetId="1" r:id="sheet"/></sheets></workbook>'
        ),
        "xl/_rels/workbook.xml.rels": relationships([
            ("sheet", "worksheet", "worksheets/sheet1.xml", ""),
            ("styles", "styles", "styles.xml", ""),
        ]),
        dates_styles: stylesheet(
            '<numFmt numFmtId="164" formatCode="yyyy-mm-dd hh:mm:ss.000"/>', xf(0) + xf(22) + xf(164)
        ),
        dates_sheet: worksheet(
            '<row r="1">'
            + "".join(
                f'<c r="{chr(ord("A") + index)}1" s="1"><v>{serial}</v></c>'
                for index, serial in enumerate(serials)
            )
            + '</row><row r="2"><c r="A2"><v>45000</v></c><c r="B2" s="0"><v>45000</v></c>'
            '<c r="C2" s="2"><v>45000.5</v></c><c r="D2" s="2"><v>-0.000001</v></c></row>'
        ),
    }
    write_zip(directory / "dates1900.xlsx", dates1900)


    # Markup compatibility around cell formats, rows, cells and a cached
    # value, with a Choice that differs from its Fallback, and a macro
    # sheet whose empty relationship id names no part.
    mc = 'xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006"'
    def alternate(choice, fallback):
        return (f'<mc:AlternateContent {mc}><mc:Choice xmlns:ext="urn:roc-xlsx:extension" Requires="ext">{choice}</mc:Choice>'
                f'<mc:Fallback>{fallback}</mc:Fallback></mc:AlternateContent>')
    compatible_book = "xl/workbook.xml"
    compatible_sheet = "xl/worksheets/sheet1.xml"
    compatible_styles = "xl/styles.xml"
    compatible = {
        "[Content_Types].xml": content_types(compatible_book, [compatible_sheet], styles=compatible_styles).replace(
            "</Types>",
            '<Override PartName="/xl/metadata.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheetMetadata+xml"/></Types>',
        ),
        "_rels/.rels": relationships([("book", "officeDocument", compatible_book, "")]),
        compatible_book: (
            f'{XML}<workbook xmlns="{SHEET}" xmlns:r="{OFFICE}"><sheets>'
            '<sheet name="Data" sheetId="1" r:id="sheet"/><sheet name="Module" sheetId="2" r:id=""/></sheets></workbook>'
        ),
        "xl/_rels/workbook.xml.rels": relationships([
            ("sheet", "worksheet", "worksheets/sheet1.xml", ""), ("styles", "styles", "styles.xml", ""),
            ("metadata", "sheetMetadata", "metadata.xml", ""),
        ]),
        # The cell metadata of a dynamic array formula, as Excel writes it,
        # which the cm attribute of G1 names.
        "xl/metadata.xml": (
            f'{XML}<metadata xmlns="{SHEET}" xmlns:xda="http://schemas.microsoft.com/office/spreadsheetml/2017/dynamicarray">'
            '<metadataTypes count="1"><metadataType name="XLDAPR" minSupportedVersion="120000" copy="1" pasteAll="1" '
            'pasteValues="1" merge="1" splitFirst="1" rowColShift="1" clearFormats="1" clearComments="1" assign="1" '
            'coerce="1" cellMeta="1"/></metadataTypes><futureMetadata name="XLDAPR" count="1"><bk><extLst>'
            '<ext uri="{bdbb8cdc-fa1e-496e-a857-3c3f30c029c3}"><xda:dynamicArrayProperties fDynamic="1" fCollapsed="0"/>'
            '</ext></extLst></bk></futureMetadata><cellMetadata count="1"><bk><rc t="1" v="0"/></bk></cellMetadata></metadata>'
        ),
        # A semicolon escaped, quoted or after a bracket token does not end the
        # first section, a repeated id's last code stands, codes are
        # ST_Xstrings, and era tokens, an Excel extension, are not date tokens.
        # Excel itself accepts every code here.
        compatible_styles: stylesheet(
            '<numFmt numFmtId="164" formatCode="\\;yyyy"/><numFmt numFmtId="165" formatCode="0.0"/>'
            '<numFmt numFmtId="165" formatCode="yyyy_x002D_mm"/><numFmt numFmtId="166" formatCode="ggg e"/>'
            '<numFmt numFmtId="167" formatCode="[Red]0;yyyy"/><numFmt numFmtId="168" formatCode="&quot;x;&quot;yyyy"/>',
            xf(0) + alternate(xf(14) + xf(14), xf(2)) + xf(14) + xf(164) + xf(165) + xf(166) + xf(167) + xf(168),
        ),
        compatible_sheet: worksheet(
            '<row r="1"><c r="A1" s="1"><v>1.5</v></c><c r="B1" s="2"><v>45000</v></c><c r="C1" s="3"><v>45000</v></c>'
            '<c r="D1" s="4"><v>45000</v></c><c r="E1" s="5"><v>45000</v></c><c r="F1" s="6"><v>45000</v></c>'
            # Metadata attributes a rewrite keeps on unchanged cells.
            '<c r="G1" cm="1"><f t="array" ref="G1">A1*2</f><v>3</v></c><c r="H1"><v>2</v></c>'
            '<c r="I1" ph="1" t="inlineStr"><is><t>p</t></is></c><c r="J1" s="7"><v>45000</v></c></row>'
            + alternate('<row r="2"><c r="A2"><v>9</v></c></row>', '<row r="2" ht="30" customHeight="1"><c r="A2" t="inlineStr"><is><t>fallback</t></is></c></row><row r="3"/>')
            + '<row r="4"><c r="A4"><v>4</v></c>' + alternate('<c r="B4"><v>9</v></c>', alternate('<c r="C4"><v>9</v></c>', '<c r="D4"><v>4</v></c>')) + '</row>'
            + '<row r="5"><c r="A5"><f>1+1</f>' + alternate('<v>9</v>', '<v>2</v>') + '</c><c r="B5">' + alternate('<v>9</v>', '') + '</c>'
            # Formula text is an ST_Xstring, escapes included.
            + '<c r="C5" t="str"><f>"a_x000D_b"&amp;_x005F_x0041_</f><v>a_x000D_b_x0041_</v></c></row>'
            + alternate('<row r="6"/>', ''),
            before=f'<sheetPr {mc}/>',
        ),
    }
    write_zip(directory / "compatibility.xlsx", compatible)

    # Spellings the schema allows that Excel refuses or misreads: an
    # xsd:unsignedInt row number with a plus sign and whitespace, a number
    # with a plus sign, and a style index padded with whitespace, which
    # Excel reads as the default.
    # Both readers accept them; this is the one fixture Excel cannot open.
    lexical = {
        "[Content_Types].xml": content_types(strict_book, [strict_sheet], styles="xl/styles.xml"),
        "_rels/.rels": relationships([("book", "officeDocument", strict_book, "")]),
        # An xsd:boolean with whitespace, which Excel reads as false.
        strict_book: (
            f'{XML}<workbook xmlns="{SHEET}" xmlns:r="{OFFICE}"><workbookPr date1904="  1  "/><sheets>'
            '<sheet name="Lexical" sheetId="1" r:id="sheet"/></sheets></workbook>'
        ),
        "xl/_rels/workbook.xml.rels": relationships([
            ("sheet", "worksheet", "worksheets/sheet1.xml", ""), ("styles", "styles", "styles.xml", ""),
        ]),
        "xl/styles.xml": stylesheet("", xf(0) + xf(14)),
        strict_sheet: worksheet('<row r=" +9 "><c r="A9"><v> +.50E+1 </v></c><c r="B9"><v>+5</v></c><c r="C9" s="1"><v>1</v></c><c r="D9" s=" 1 "><v>2</v></c></row>'),
    }
    write_zip(directory / "lexical.xlsx", lexical)

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    corpus(args.output)
