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
			Stdout.line!("Usage: bench <workbook.xlsx> <iterate|collect|first|open|values> <iterations>")?
			return Err(BadArguments)
		}
	}
	mode = match OsStr.display(mode_arg) {
		"iterate" => Iterate
		"collect" => Collect
		"first" => First
		"open" => Open
		"values" => Values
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
		First => bench_scan!(bytes, iterations, First)
		Values => bench_values!(bytes, iterations)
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
			First => {
				var $sheet_counts = empty_counts
				for result in sheet.rows() {
					$sheet_counts = count_row($sheet_counts, result?)
					break
				}
				$sheet_counts
			}
		}
		$counts = {
			rows: $counts.rows + counts.rows,
			cells: $counts.cells + counts.cells,
			row_sum: $counts.row_sum + counts.row_sum,
		}
		$completed = $completed + 1
	}

	print_counts!($counts, iterations)
}

bench_values! = |bytes, iterations| {
	workbook = Xlsx.open(bytes, {})?
	sheet = workbook.sheets().first() ? |_| NoSheets
	var $completed = 0.U32
	var $counts = empty_counts
	var $numbers = 0.U64
	var $number_sum = 0.0.F64
	var $dates = 0.U64
	var $date_sum = 0.U64
	var $time_sum = 0.U64
	var $out_of_range = 0.U64
	while $completed < iterations {
		for result in sheet.rows() {
			row = result?
			$counts = count_row($counts, row)
			for cell in row.cells {
				match cell.value {
					Number(number) => {
						$numbers = $numbers + 1
						$number_sum = $number_sum + number.to_f64()
					}
					DateTime(date) => match date.parts() {
						Ok(parts) => {
							$dates = $dates + 1
							$date_sum = $date_sum + parts.year.to_u64() * 10_000 + parts.month.to_u64() * 100 + parts.day.to_u64()
							$time_sum = $time_sum + parts.hour.to_u64() * 3_600_000 + parts.minute.to_u64() * 60_000 + parts.second.to_u64() * 1_000 + parts.millisecond.to_u64()
						}
						Err(OutOfRange) => {
							$out_of_range = $out_of_range + 1
						}
					}
					_ => {}
				}
			}
		}
		$completed = $completed + 1
	}
	print_counts!($counts, iterations)?
	Stdout.line!("${$numbers.to_str()} numbers, numeric sum ${$number_sum.to_str()}, ${$dates.to_str()} calendar dates, date sum ${$date_sum.to_str()}, millisecond sum ${$time_sum.to_str()}, ${$out_of_range.to_str()} out of range")
}

print_counts! = |counts, iterations|
	Stdout.line!("${counts.rows.to_str()} rows, ${counts.cells.to_str()} cells, row-number sum ${counts.row_sum.to_str()} (${iterations.to_str()} scans)")
