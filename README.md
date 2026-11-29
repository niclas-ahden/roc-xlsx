# roc-xlsx

Read, edit, save, and create XLSX spreadsheets in pure Roc, with one module: `Xlsx`.

- `Xlsx.open` reads a workbook's sheet list, shared strings and cell formats. Each sheet's rows are read lazily, one at a time, as typed cells.
- `sheet.with_rows` replaces a worksheet's rows, and `workbook.to_bytes()` saves the workbook with every other part of the original package intact.
- `Xlsx.create` writes a new workbook of typed values on any number of sheets.

View the API documentation at [https://niclas-ahden.github.io/roc-xlsx/](https://niclas-ahden.github.io/roc-xlsx/). Release 0.2.7 has the earlier, text-only `Xlsx.create({ headers, rows })`; to use the API described here from this checkout, set the `xlsx` dependency in your app to the relative path to `package/main.roc`.

## Quick start

```roc
app [main!] {
    pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
    xlsx: "../package/main.roc",
}

import pf.Path
import pf.Stdout
import xlsx.Xlsx

main! = |_args| {
    bytes = Xlsx.create(
        [
            {
                name: "Scores",
                rows: [
                    [Text("Name"), Text("Email"), Text("Score")],
                    [Text("Alice"), Text("alice@example.com"), Number(95)],
                    [Text("Bob"), Text("bob@example.com"), Number(87)],
                ],
            },
        ],
    )?

    Path.write_bytes!(Path.utf8("example.xlsx"), bytes)?
    Stdout.line!("Wrote example.xlsx (${bytes.len().to_str()} bytes)")
}
```

See [examples](examples/) for runnable programs.

## Reading workbooks

```roc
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

`workbook.sheets()` lists the worksheets in workbook order, each with its `name()` and `visibility()`, and `workbook.sheet(name)` finds one by name, without regard to case as Excel compares them. `sheet.rows()` is an iterator, so a loop that stops early, after a header say, reads no further into the sheet; `sheet.read_rows()` collects them all. The reader keeps the input archive, the shared strings and one inflated worksheet in memory, and parses that worksheet's XML one row at a time.

Rows and columns are one-based, and only rows and cells present in the worksheet XML are visited, so gaps stay sparse. `Xlsx.cell_reference({ row, column })` gives a cell's A1 name. A cell's value is `Blank`, `Text`, `Number`, `DateTime`, `Boolean`, `Error` or `IsoDate`, and a formula cell's value is its stored result.

- An `Xlsx.Number` keeps the file's spelling (`to_str`) and converts to `F64` or, exactly, to `Dec` (`to_f64`, `to_dec`).
- Excel stores dates and times as serial numbers with a date or time number format. The reader reads the stylesheet, so such a cell is a `DateTime`: its `serial()`, its workbook's date `system()`, and its calendar `parts()`, which keep the 1900 system's day 0 and fictitious 1900-02-29 as ECMA-376 specifies.
- Formulas are `Formula`, `SharedFormula` (the `Source` of a group or a `Member`), `ArrayFormula` or `DataTableFormula`, or `Constant` for none.
- A cell's `style` gives its index into the workbook's cell formats and its `number_format()`.

The reader enforces what ECMA-376 requires of a worksheet: rows, and the cells of each row, in increasing order within Excel's grid, style indexes that name a cell format, typed values in their lexical spaces, and unique sheet names. It handles UTF-8 and BOM-marked UTF-16 XML and Strict OOXML. Where producers wrap cell formats, rows, cells or values in `mc:AlternateContent`, it reads the Fallback, as ECMA-376 Part 3 directs a consumer that understands none of a Choice's extensions; alternate content around the grid itself is `UnsupportedWorksheetMarkup`. A sheet with an empty relationship id, as Excel writes for a macro module sheet, is an empty worksheet, as Excel opens it. Text keeps its leading and trailing whitespace only where the file marks it `xml:space="preserve"`, as Excel reads it.

`Xlsx.open(bytes, limits)` bounds the entry count, the inflated size of each kind of part, and XML depth, attributes and elements; pass `{}` for the defaults. Opening reports an `OpenError` and reading rows a `RowsError`, and a limit that is exceeded is `LimitExceeded` naming the limit.

## Editing and saving workbooks

```roc
mark_paid = |bytes| {
    workbook = Xlsx.open(bytes, {})?
    sheet = workbook.sheet("Invoices")?
    rows = sheet.read_rows()?
    paid = rows.map(|row| { ..row, cells: row.cells.map(|cell| if cell.column == 4 { ..cell, value: Boolean(Bool.True) } else cell) })
    edited = sheet.with_rows(paid)?
    Ok(edited.to_bytes())
}
```

`sheet.with_rows(rows)` returns the workbook with that worksheet's rows replaced. Everything else in the worksheet stays as it was, such as column widths, merged cells and conditional formats, and each row keeps its attributes, such as its height. Cells are written from their `Cell` records: text as inline strings, dates in the workbook's own date system, and every formula type. A cell written back as it was read keeps the attributes the record does not model, such as the `cm` and `vm` metadata of dynamic arrays and rich values; a changed cell does not, since they described what it held before. Because cached formula results elsewhere can be stale once cells change, the edit asks Excel to recalculate when it opens the workbook, and drops the calculation chain, which Excel rebuilds. The rows are checked as the reader checks them, and a problem is an `EditError` naming the sheet, row and column.

`workbook.to_bytes()` writes the workbook as a fresh ZIP. Every part an edit did not touch keeps its name and its compressed payload, so styles, charts and everything else outside the row model are kept. `workbook.chunks()` yields the same bytes one ZIP entry at a time, then the directory, for writing to a sink without holding the whole output. Opening checks that every entry can be copied, so saving cannot fail.

```roc
File.with_writer!(path, Truncate, {}, |file| {
    for chunk in workbook.chunks() {
        file.write_bytes!(chunk)?
    }
    Ok({})
})
```

See [examples/repackage](examples/repackage/main.roc) for a runnable program.

## Creating workbooks

`Xlsx.create` takes a list of sheets, each a name and rows of values from cell A1. A `Blank` leaves its cell out. Numbers are written as given; `Number(95)` and `Number(0.1)` are literals, and `Xlsx.Number.from_dec`, `from_f64` and `from_str` build others. `Xlsx.DateTime.from_parts({ year, month, day, hour, ... })` makes a date and time, written as a 1900-system serial with a `yyyy-mm-dd` format, or `yyyy-mm-dd hh:mm:ss` when it has a time of day.

Text is written as given: leading and trailing whitespace and line endings, carriage returns included, are kept. Characters XML cannot express, such as control characters, are written with the `_xHHHH_` escapes that Excel decodes on load.

Excel's rules are checked rather than left to Excel to reject: sheet names of 1 to 31 characters, without `: \ / ? * [ ]`, control characters, or an apostrophe at either end, not `History`, and unique without regard to case; at most 1,048,576 rows and 16,384 columns per sheet; at most 32,767 characters of text per cell; and ISO 8601 text for an `IsoDate`. A problem is a `CreateError`. [Excel specifications and limits](https://support.microsoft.com/en-us/excel/excel-specifications-and-limits)

## Validation

Run `./tests.roc` in the development shell for the package tests, the integration tests, the fuzz targets, and the correctness oracles.

- The package's `expect`s state the rules of ECMA-376 and Excel the code implements, such as the date systems, number format codes, and ordering of rows and cells.
- An independent Python reader under [oracle/](oracle/) projects every fixture with `zipfile` and ElementTree, from the standard rather than from the package. The harness checks that both readers agree, that saving preserves every part and its compressed payload, that rewriting every sheet's rows changes nothing a reader sees and nothing outside the rows, and that the Roc writer's typed output reads back as written. With LibreOffice available, it also checks that Calc reads what the package writes and the package reads what Calc writes; on macOS, `oracle/check.py --excel` has Microsoft Excel open every fixture, created workbook and rewrite and checks that it reads what the package reads.
- `fuzz/smoke.roc` checks every [roc-fuzz](https://github.com/lukewilliamboswell/roc-fuzz) target under `fuzz/` on Apple Silicon macOS and x86-64 Linux: a reference model of sparse row and cell coordinates, searched exhaustively over short grids; proofs that the coordinate arithmetic cannot overflow; and round trips with allocation ceilings. Each target's source explains its property and how to run a longer campaign.

The [worksheet benchmark](examples/bench/README.md) includes a reproducible fixture and commands to sample the reader and the writer.

## How it is built

An XLSX file is a ZIP archive of XML parts. The package writes worksheet XML directly and uses roc-xml to render package metadata. It uses roc-parser to read XML and roc-zip for the archive. The library is pure Roc. [roc-xml](https://github.com/niclas-ahden/roc-xml) · [roc-parser](https://github.com/lukewilliamboswell/roc-parser) · [roc-zip](https://github.com/lukewilliamboswell/roc-zip)
