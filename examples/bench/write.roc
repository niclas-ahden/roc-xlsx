## Generate a workbook of inline strings for writer benchmarks.
app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	xlsx: "../../package/main.roc",
}

import pf.OsStr
import pf.Path
import pf.Stderr
import pf.Stdout
import xlsx.Xlsx

main! : List(OsStr) => Try({}, _)
main! = |args| {
	(rows_arg, output, sheet_count) = match args {
		[rows, path] => (rows, Path.from_os_str(path), 1.U64)
		[rows, path, sheets] => (rows, Path.from_os_str(path), U64.from_str(OsStr.display(sheets)) ? |_| InvalidSheetCount)
		_ => {
			Stderr.line!("Usage: xlsx-write-bench ROWS OUTPUT.xlsx [SHEETS]")?
			return Err(Usage)
		}
	}
	count = U64.from_str(OsStr.display(rows_arg)) ? |_| InvalidRowCount
	if count == 0 or count >= 1_048_576 {
		return Err(InvalidRowCount)
	}
	if sheet_count == 0 {
		return Err(InvalidSheetCount)
	}
	header = ["Index", "Label", "Unicode", "Code", "Empty"].map(|text| Text(text))
	sheets = List.repeat({}, sheet_count).map_with_index(
		|_, index| {
			name = if (sheet_count == 1) "Sheet1" else "Region ${(index + 1).to_str()}"
			label = if (sheet_count == 1) "metrics & figures" else "${name} & figures"
			rows = List.repeat({}, count).map_with_index(|_, row| [Text(row.to_str()), Text(label), Text("α β"), Text("literal _x0010_"), Text("")])
			{ name, rows: rows.prepend(header) }
		},
	)
	bytes = Xlsx.create(sheets)?
	Path.write_bytes!(output, bytes)?
	Stdout.line!("Wrote ${bytes.len().to_str()} bytes")
}
