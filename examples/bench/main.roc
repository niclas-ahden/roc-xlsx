app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	xlsx: "../../package/main.roc",
}

import pf.OsStr
import pf.Path
import pf.Stdout
import xlsx.Xlsx

Counts : { rows : U64, cells : U64, row_sum : U64 }

empty_counts : Counts
empty_counts = { rows: 0, cells: 0, row_sum: 0 }

count_row : Counts, Xlsx.Row -> Counts
count_row = |counts, row| {
	rows: counts.rows + 1,
	cells: counts.cells + row.cells.len(),
	row_sum: counts.row_sum + row.number.to_u64(),
}

main! = |args| {
	{ filename, mode_arg, iterations_arg } = match args {
		[a, b, c] => { filename: a, mode_arg: b, iterations_arg: c }
		_ => {
			Stdout.line!("Usage: bench <workbook.xlsx> <iterate|collect|open> <iterations>")?
			return Err(BadArguments)
		}
	}
	mode = match OsStr.display(mode_arg) {
		"iterate" => Iterate
		"collect" => Collect
		"open" => Open
		_ => return Err(BadMode)
	}
	iterations = U32.from_str(OsStr.display(iterations_arg)) ? |_| BadIterations
	if iterations == 0 {
		return Err(BadIterations)
	}

	bytes = Path.read_bytes!(Path.from_os_str(filename))?
	match mode {
		Open => bench_open!(bytes, iterations)
		Iterate => bench_scan!(bytes, iterations, Iterate)
		Collect => bench_scan!(bytes, iterations, Collect)
	}
}

bench_open! = |bytes, iterations| {
	var $sheets = 0.U64
	var $completed = 0.U32
	while $completed < iterations {
		workbook = Xlsx.open(bytes, {})?
		$sheets = $sheets + workbook.sheets().len()
		$completed = $completed + 1
	}
	Stdout.line!("${$completed.to_str()} workbooks, ${$sheets.to_str()} sheets")
}

bench_scan! = |bytes, iterations, mode| {
	workbook = Xlsx.open(bytes, {})?
	sheet = workbook.sheets().first() ? |_| NoSheets
	var $completed = 0
	var $counts = empty_counts

	while $completed < iterations {
		counts = match mode {
			Iterate => {
				var $sheet_counts = empty_counts
				for result in sheet.rows() {
					$sheet_counts = count_row($sheet_counts, result?)
				}
				$sheet_counts
			}
			Collect => sheet.read_rows()?.fold(empty_counts, count_row)
		}
		$counts = {
			rows: $counts.rows + counts.rows,
			cells: $counts.cells + counts.cells,
			row_sum: $counts.row_sum + counts.row_sum,
		}
		$completed = $completed + 1
	}

	Stdout.line!("${$counts.rows.to_str()} rows, ${$counts.cells.to_str()} cells, row-number sum ${$counts.row_sum.to_str()} (${iterations.to_str()} scans)")
}
