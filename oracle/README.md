# XLSX correctness oracles

Run the snapshot and round-trip checks with Python 3.10 or newer and the
repository's Roc compiler.

```sh
python3 oracle/check.py
python3 oracle/check.py --soffice /path/to/soffice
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
  cells out of order, instead of dropping them. The driver also checks that iterating a sheet's rows,
  collecting them, and looking the sheet up by name agree.
- The round-trip check verifies both `to_bytes` and `chunks`. It compares the ZIP member sets and both the compressed and
  decompressed payload of every part, then parses the resulting workbook
  through the Roc reader again.
- The LibreOffice check asks Calc to export a self-authored OpenDocument
  spreadsheet as XLSX. It checks two sheets with known sparse text, numeric
  values, booleans, formulas and cached results, then runs the Roc reader and
  both round trips on the exported workbook. Calc opens and resaves the
  original and repacked XLSX files, and the harness compares those results.
  The harness also checks the CSV values Calc reads from `Xlsx.create` and
  reports the LibreOffice version.

The self-authored fixtures in [make_fixtures.py](make_fixtures.py) are
regenerable with Python's standard library. They cover relationships with
relocated and case-insensitive part targets, Strict OOXML, both UTF-16 byte orders, shared and rich text,
escaped sheet names and cell text, explicitly typed dates, custom and
built-in number formats with date-time and look-alike codes, serial dates in
both date systems at their range and rounding boundaries, style IDs, sparse
and inferred coordinates, empty rows and worksheets, formula caches, shared,
array and data-table formulas with calculation hints, and an opaque binary
part. The archive fixtures exercise ZIP
data descriptors and ZIP64 local headers. Generate and inspect a fixture
with the following commands.

```sh
python3 oracle/make_fixtures.py /tmp/roc-xlsx-fixtures
python3 oracle/snapshot.py /tmp/roc-xlsx-fixtures/relocated.xlsx
```
