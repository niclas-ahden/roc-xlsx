## Open, read, edit, save, and verify the first worksheet on each iteration.
app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	xlsx: "../../package/main.roc",
}

import pf.OsStr
import pf.Path
import pf.Stderr
import pf.Stdout
import xlsx.Xlsx

main! = |args| {
	(input, iterations, output) = match args {
		[file, count, destination] => (Path.from_os_str(file), U32.from_str(OsStr.display(count)) ? |_| BadIterations, Path.from_os_str(destination))
		_ => {
			Stderr.line!("Usage: xlsx-lifecycle-bench INPUT.xlsx ITERATIONS OUTPUT.xlsx")?
			return Err(BadArguments)
		}
	}
	if iterations == 0 {
		return Err(BadIterations)
	}
	bytes = Path.read_bytes!(input)?
	var $completed = 0.U32
	var $rows_seen = 0.U64
	var $cells_seen = 0.U64
	var $bytes_saved = 0.U64
	while $completed < iterations {
		workbook = Xlsx.open(bytes, {})?
		sheet = workbook.sheets().first() ? |_| NoSheets
		rows = sheet.read_rows()?
		first = rows.first() ? |_| NoRows
		cell = first.cells.first() ? |_| NoCells
		replacement = { ..cell, value: Number(42), formula: Constant }
		edited_row = { ..first, cells: first.cells.drop_first(1).prepend(replacement) }
		saved = sheet.with_rows(rows.drop_first(1).prepend(edited_row))?.to_bytes()
		reopened = Xlsx.open(saved, {})?
		new_sheet = reopened.sheet(sheet.name())?
		var $value = Blank
		for result in new_sheet.rows() {
			first_cell = result?.cells.first() ? |_| NoCells
			$value = first_cell.value
			break
		}
		if $value != Number(42) {
			return Err(RoundTripMismatch)
		}
		$rows_seen = $rows_seen + rows.len()
		$cells_seen = $cells_seen + rows.fold(0.U64, |total, row| total + row.cells.len())
		$bytes_saved = $bytes_saved + saved.len()
		$completed = $completed + 1
		if $completed == iterations {
			Path.write_bytes!(output, saved)?
		}
	}
	Stdout.line!("${iterations.to_str()} cycles, ${$rows_seen.to_str()} rows, ${$cells_seen.to_str()} cells, ${$bytes_saved.to_str()} bytes serialized")
}
