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
  input workbook into `roc-xlsx-snapshot/1`. The Roc test driver projects the
  same workbook through the public reader. The harness compares the date system, sheet order,
  names, visibility, package paths, ordered sparse rows, cell references,
  styles, typed values, formula text, and formula attributes. Numeric and
  explicit date values retain their OOXML spelling.
- The round-trip check verifies both the contiguous and chunked archive
  writers. It compares the ZIP member sets and both the compressed and
  decompressed payload of every part, then parses the resulting workbook
  through the Roc reader again.
- The LibreOffice check asks Calc to write an XLSX from known source data.
  The Roc reader, Python reader, and round-trip checks all run on that
  workbook. Calc also reads the repacked workbook and an XLSX produced by
  `Xlsx.create`, with their CSV values checked against the original data.
  The harness reports the LibreOffice version used.

The self-authored fixtures in [make_fixtures.py](make_fixtures.py) are
regenerable with Python's standard library. They cover relationships with
relocated parts, Strict OOXML, both UTF-16 byte orders, shared and rich text,
escaped control characters and surrogate pairs, explicitly typed dates, style
IDs, sparse and inferred coordinates, empty rows and worksheets, formula
caches and shared formulas, plus an opaque binary part. View an individual fixture's independent
snapshot with the following commands.

```sh
python3 oracle/make_fixtures.py /tmp/roc-xlsx-fixtures
python3 oracle/snapshot.py /tmp/roc-xlsx-fixtures/relocated.xlsx
```
