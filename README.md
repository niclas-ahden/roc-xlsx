# roc-xlsx

Read, generate, and repackage XLSX spreadsheets in Roc.

`Xlsx.create` takes headers and rows and returns the bytes of a minimal but valid XLSX file, ready to write to disk or serve on the fly. All cells are stored as inline strings.

`Reader.open` reads workbook metadata from XLSX bytes. Read individual worksheets as sparse rows, or fold over their rows without collecting the sheet.

View the API documentation at [https://niclas-ahden.github.io/roc-xlsx/](https://niclas-ahden.github.io/roc-xlsx/).

## Quick start

```roc
app [main!] {
    pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
    xlsx: "https://github.com/niclas-ahden/roc-xlsx/releases/download/0.2.7/6bfy4TGX79eZ8V2hJww22mJJqkBGu2jtf1hMiF8TXPMw.tar.zst",
}

import pf.Path
import pf.Stdout
import xlsx.Xlsx

main! = |_args| {
    bytes = Xlsx.create({
        headers: ["Name", "Email", "Score"],
        rows: [
            ["Alice", "alice@example.com", "95"],
            ["Bob", "bob@example.com", "87"],
            ["Carol", "carol@example.com", "92"],
        ],
    })

    Path.write_bytes!(Path.utf8("example.xlsx"), bytes)?
    Stdout.line!("Wrote example.xlsx (${bytes.len().to_str()} bytes)")
}
```

See [examples](examples/) for a runnable program.

## Cell values

The writer preserves leading and trailing whitespace and line endings, including carriage returns. It writes characters XML cannot express, such as control characters, using the `_xHHHH_` escapes that Excel decodes on load. Excel imposes its own limits, including 32,767 characters and 253 line feeds per cell. [Excel specifications and limits](https://support.microsoft.com/en-us/excel/excel-specifications-and-limits)

## Reading workbooks

To use the reader from this checkout, set the `xlsx` dependency in your app to the relative path to `package/main.roc`.

```roc
import xlsx.Reader

count_cells = |bytes| {
    workbook = Reader.open(bytes)?
    var $count = 0.U64
    for sheet in workbook.sheets() {
        $count = workbook.fold_rows(sheet, $count, |count, row| count + row.cells.len())?
    }
    Ok($count)
}
```

Rows and columns are one-based. Only rows and cells present in the worksheet XML are visited, so gaps remain sparse. The reader handles UTF-8 and BOM-marked UTF-16 XML, resolves shared and inline strings, reads typed values, and returns stored formulas and their cached results. Numbers retain their original decimal spelling. Dates stored as Excel serials are exposed as numbers with their style index and the workbook's date system. Explicit date cells carry their ISO text.

`workbook.read_rows(sheet)` collects a sheet into a list. The fold keeps the input archive, shared strings and one inflated worksheet in memory, then reads the XML one row at a time. `Reader.open_with(bytes, limits)` lets callers set bounds on inflation and XML parsing.

The reader reports `UnsupportedWorksheetMarkup` when it encounters `mc:AlternateContent` wrapping grid data at a worksheet, row, or cell boundary. Archive repackaging preserves the original markup.

## Repackaging workbooks

`Reader.archive(workbook)` returns the indexed package for round trips. Pass it to `Archive.repack` for a fresh ZIP containing the same XLSX parts, including styles and other workbook data outside the row model. Use `Archive.writer` and `Archive.next` to write each ZIP entry and the final directory directly to a sink. The repackager transfers the compressed payloads directly and rebuilds the ZIP headers.

```sh
roc examples/repackage/main.roc input.xlsx output.xlsx
```

## Creating new workbooks

- All cells are strings (no number/date formatting)
- Single sheet only ("Sheet1")
- No styling (fonts, colors, borders)
- No formulas
- Excel opens at most 1,048,576 rows and 16,384 columns per sheet

## Validation

Run `./tests.roc` in the development shell for the package tests and independent workbook snapshots. The Python oracle compares decoded rows and cells, checks that both round-trip paths preserve every part and its compressed payload, and runs interoperability checks when LibreOffice is available.

The [worksheet benchmark](examples/bench/README.md) includes a reproducible fixture and commands to sample the reader.

## How it is built

An XLSX file is a ZIP archive of XML parts. The package uses [roc-xml](https://github.com/niclas-ahden/roc-xml) to write XML, [roc-parser](https://github.com/lukewilliamboswell/roc-parser) to read XML, and [roc-zip](https://github.com/lukewilliamboswell/roc-zip) for the archive. The library is pure Roc.
