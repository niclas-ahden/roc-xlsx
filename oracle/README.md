# XLSX correctness oracles

Run the snapshot and round-trip checks with Python 3.10 or newer and the
repository's Roc compiler.

```sh
python3 oracle/check.py
python3 oracle/check.py --soffice /path/to/soffice
python3 oracle/check.py --excel
```

The harness builds the Roc test driver once and creates all input and output
files in a temporary directory.

- The Python reader uses `zipfile` and `xml.etree.ElementTree` to project each
  input workbook into `roc-xlsx-snapshot/3`. The Roc test driver projects the
  same workbook through the public reader. The harness compares sheet order,
  names, visibility, ordered sparse rows, cell references, styles, typed
  values, and typed formulas. A cell's style is its `cellXfs` index and the
  resolved number format: a custom `numFmt` code, the fixed code of a
  built-in format from ECMA-376 Part 1, 18.8.30, or the id of a built-in
  format without a fixed code. A number in a date-time format is a
  `datetime` with its serial, the workbook's date system, and its calendar
  date and time computed independently from 18.17.4 (including the 1900
  leap-year bug), or none outside the valid range. A cell typed `d` is an
  `isodate`. A format is date-time by its built-in id (14 to 22, 27 to 36,
  45, 47, 50 to 58) or, for a code, when its first section has a date or
  time token outside literals and brackets and no elapsed-time token such
  as `[h]`. The Python projection raises on a formula attribute or type
  outside the formula model, an xf index outside `cellXfs`, and rows or
  cells out of order, instead of dropping them. The driver also checks that
  iterating a sheet's rows, collecting them, and looking the sheet up by name
  agree.
- The round-trip check verifies both `to_bytes` and `chunks`. It compares the
  ZIP member sets and both the compressed and decompressed payload of every
  part, then parses the resulting workbook through the Roc reader again.
- The rewrite check has the driver replace every sheet's rows with the rows
  it read, through `sheet.with_rows`, and save. Both readers must project the
  rewritten workbook exactly as the original. Every part but the worksheets,
  the workbook part, its relationships, the content types and the
  calculation chain must keep its compressed payload; each worksheet must be
  unchanged outside its `sheetData` and dimension, and each row must keep its
  attributes but the span hint. The dimension and the calculation chain must
  be gone, and the workbook must ask for a full calculation on load.
- The writer check reads the driver's `Xlsx.create` output, a sheet of text
  and a sheet of every other kind of value, against content written
  independently in `check.py`, including each date's calendar parts and
  number format.
- The LibreOffice check asks Calc to export a self-authored OpenDocument
  spreadsheet as XLSX. It checks two sheets with known sparse text, numeric
  values, booleans, formulas and cached results, then runs the Roc reader and
  both round trips on the exported workbook. Calc opens and resaves the
  original, repacked and rewritten XLSX files, and the harness compares
  those results. Calc also reads the `Xlsx.create` output, both as CSV for
  the text sheet and by resaving the typed sheet, compared by meaning since
  Calc keeps 15 significant digits and turns logical constants into
  formulas. The harness reports the LibreOffice version.

With `--excel`, on macOS with Microsoft Excel installed, Excel opens every
fixture, the Roc writer's workbook and every row rewrite, and saves each
again; what Excel saved must mean what the Python reader read. Numbers and
dates compare to 15 significant digits, an ISO date compares as the serial of
its instant, formula cells compare only as formulas because Excel
recalculates them, and cells an array formula or data table covers, which
Excel fills in, are skipped. Three fixtures are valid under the standard but
refused by Excel, and are not opened: `lexical.xlsx` (an `xsd:unsignedInt`
or `xsd:boolean` with a plus sign or whitespace, and a number with a plus
sign), `opc-targets.xlsx` (colons in part names), and `streamed-zip64.xlsx`
(ZIP data descriptors with ZIP64 local headers). Their rewrites are checked,
but for opc-targets, whose part names a rewrite keeps.

The self-authored fixtures in [make_fixtures.py](make_fixtures.py) are
regenerable with Python's standard library. They cover relationships with
relocated and case-insensitive part targets, Strict OOXML, both UTF-16 byte orders, shared and rich text,
escaped sheet names and cell text, explicitly typed dates, custom and
built-in number formats with date-time and look-alike codes, serial dates in
both date systems at their range and rounding boundaries, style IDs, sparse
and inferred coordinates, empty rows and worksheets, formula caches, shared,
array and data-table formulas with calculation hints, markup-compatibility
alternate content around cell formats, rows, cells and values, a sheet with
an empty relationship id, escaped formula text and error codes, a
calculation chain,
column widths, merged cells, a dimension and row heights around the grid, an
existing `calcPr`, and an opaque binary part. The archive fixtures exercise ZIP
data descriptors and ZIP64 local headers. Generate and inspect a fixture
with the following commands.

```sh
python3 oracle/make_fixtures.py /tmp/roc-xlsx-fixtures
python3 oracle/snapshot.py /tmp/roc-xlsx-fixtures/relocated.xlsx
```
