# roc-xlsx

Read, save, and create XLSX spreadsheets in Roc, with one module: `Xlsx`.

`Xlsx.open` reads a workbook's sheet list and shared strings from XLSX bytes. Each sheet's rows are read lazily, one at a time, as typed cells. `workbook.to_bytes()` saves the workbook with every part of the original package intact. `Xlsx.create` takes headers and rows and returns the bytes of a minimal but valid XLSX file.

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
import xlsx.Xlsx

total_score = |bytes| {
    workbook = Xlsx.open(bytes, {})?
    sheet = workbook.sheet("Scores")?
    var $total = 0.0
    for result in sheet.rows() {
        row = result?
        for cell in row.cells {
            match cell.value {
                Number(number) => {
                    $total = $total + number.to_f64()
                }
                _ => {}
            }
        }
    }
    Ok($total)
}
```

`workbook.sheets()` lists the worksheets in workbook order, each with its `name()` and `visibility()`. `sheet.rows()` is an iterator, so a loop that stops early, after a header say, reads no further into the sheet; `sheet.read_rows()` collects them all. The reader keeps the input archive, the shared strings and one inflated worksheet in memory, and parses that worksheet's XML one row at a time.

Rows and columns are one-based, and only rows and cells present in the worksheet XML are visited, so gaps stay sparse. `Xlsx.cell_reference({ row, column })` gives a cell's A1 name. A cell's value is `Blank`, `Text`, `Number`, `DateTime`, `Boolean`, `Error` or `IsoDate`; a formula cell's value is its stored result. An `Xlsx.Number` keeps the file's spelling (`to_str`) and converts to `F64` or, exactly, to `Dec` (`to_f64`, `to_dec`). Excel stores dates and times as serial numbers with a date or time number format, and the reader reads the stylesheet so that such a cell is a `DateTime`: its `serial()`, its workbook's `system()`, and its calendar `parts()`, with the 1900 system's fictitious 1900-02-29 kept as ECMA-376 specifies. Formulas are tagged plain, shared, array or data-table, and each cell's style gives its index into the workbook's cell formats and its `number_format()`.

The reader handles UTF-8 and BOM-marked UTF-16 XML and Strict OOXML. It reports `UnsupportedWorksheetMarkup` when `mc:AlternateContent` wraps grid data at a worksheet, row, or cell boundary. `Xlsx.open(bytes, limits)` bounds the entry count, the inflated size of each kind of part, and XML depth, attributes and elements; pass `{}` for the defaults. Opening reports an `OpenError` and reading rows a `RowsError`, and a limit that is exceeded is `LimitExceeded` naming the limit.

## Saving workbooks

`workbook.to_bytes()` writes the workbook back out as a fresh ZIP with the same parts, each with its original name and compressed payload, so styles, charts and everything else outside the row model are kept. `workbook.chunks()` yields the same bytes one ZIP entry at a time, then the directory, for writing to a sink without holding the whole output. Opening checks that every entry can be copied, so saving cannot fail.

```roc
File.with_writer!(path, Truncate, {}, |file| {
    for chunk in workbook.chunks() {
        file.write_bytes!(chunk)?
    }
    Ok({})
})
```

See [examples/repackage](examples/repackage/main.roc) for a runnable program.

## Creating new workbooks

- All cells are strings (no number/date formatting)
- Single sheet only ("Sheet1")
- No styling (fonts, colors, borders)
- No formulas
- Excel opens at most 1,048,576 rows and 16,384 columns per sheet

## Validation

Run `./tests.roc` in the development shell for the package tests and independent workbook snapshots. The Python oracle compares decoded rows and cells, checks that both round-trip paths preserve every part and its compressed payload, and runs interoperability checks when LibreOffice is available.

`./tests.roc` also runs `fuzz/smoke.roc`, which checks every [roc-fuzz](https://github.com/lukewilliamboswell/roc-fuzz) target under `fuzz/` on Apple Silicon macOS and x86-64 Linux: a reference model of sparse row and cell coordinates, searched exhaustively over short grids; proofs that the coordinate arithmetic cannot overflow; and a save round trip with allocation ceilings for the chunked writer. Each target's source explains its property and how to run a longer campaign.

The [worksheet benchmark](examples/bench/README.md) includes a reproducible fixture and commands to sample the reader.

## How it is built

An XLSX file is a ZIP archive of XML parts. The package uses [roc-xml](https://github.com/niclas-ahden/roc-xml) to write XML, [roc-parser](https://github.com/lukewilliamboswell/roc-parser) to read XML, and [roc-zip](https://github.com/lukewilliamboswell/roc-zip) for the archive. The library is pure Roc.
