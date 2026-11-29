## Replace a cell in the first worksheet and repeatedly serialize the edited workbook.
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
	{ input, iterations_arg, output } = match args {
		[a, b, c] => { input: a, iterations_arg: b, output: c }
		_ => {
			Stderr.line!("Usage: xlsx-edit-bench INPUT.xlsx ITERATIONS OUTPUT.xlsx")?
			return Err(BadArguments)
		}
	}
	iterations = U32.from_str(OsStr.display(iterations_arg)) ? |_| BadIterations
	if iterations == 0 {
		return Err(BadIterations)
	}

	bytes = Path.read_bytes!(Path.from_os_str(input))?
	workbook = Xlsx.open(bytes, {})?
	sheet = workbook.sheets().first() ? |_| NoSheets
	rows = sheet.read_rows()?
	first = rows.first() ? |_| NoRows
	cell = first.cells.first() ? |_| NoCells
	replacement = { ..cell, value: Number(42), formula: Constant }
	edited_row = { ..first, cells: first.cells.drop_first(1).prepend(replacement) }
	edited_rows = rows.drop_first(1).prepend(edited_row)
	var $completed = 0.U32
	var $total_bytes = 0.U64
	while $completed < iterations {
		edited = sheet.with_rows(edited_rows)?
		saved = edited.to_bytes()
		$completed = $completed + 1
		$total_bytes = $total_bytes + saved.len()
		if $completed == iterations {
			Path.write_bytes!(Path.from_os_str(output), saved)?
		}
	}
	Stdout.line!("${$completed.to_str()} edits, ${$total_bytes.to_str()} bytes serialized")
}
