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
	{ count, output } = match args {
		[rows, path] => {
			parsed = U64.from_str(OsStr.display(rows)) ? |_| InvalidRowCount
			if parsed == 0 or parsed >= 1_048_576 {
				return Err(InvalidRowCount)
			}
			{ count: parsed, output: Path.from_os_str(path) }
		}
		_ => {
			Stderr.line!("Usage: xlsx-write-bench ROWS OUTPUT.xlsx")?
			return Err(Usage)
		}
	}
	header = ["Index", "Label", "Unicode", "Code", "Empty"].map(|text| Text(text))
	rows = List.repeat({}, count).map_with_index(|_, index| [Text(index.to_str()), Text("metrics & figures"), Text("α β"), Text("literal _x0010_"), Text("")])
	bytes = Xlsx.create([{ name: "Sheet1", rows: rows.prepend(header) }])?
	Path.write_bytes!(output, bytes)?
	Stdout.line!("Wrote ${bytes.len().to_str()} bytes")
}
