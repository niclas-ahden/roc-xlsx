app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	xlsx: "../../package/main.roc",
}

import pf.File
import pf.OsStr
import pf.Path
import pf.Stdout
import xlsx.Xlsx

# Line records carry arbitrary Unicode, whitespace, and control characters as
# hex-encoded UTF-8. oracle/check.py decodes them into the same JSON snapshot
# that the independent Python reader produces.
main! = |args| {
	match args {
		[command, from] => {
			input = Path.from_os_str(from)
			match OsStr.to_str_try(command) {
				Ok("snapshot") => snapshot!(input)
				Ok("create") => write_fixture!(input)
				_ => Err(InvalidOracleArguments)
			}
		}
		[command, from, to] => {
			input = Path.from_os_str(from)
			output = Path.from_os_str(to)
			match OsStr.to_str_try(command) {
				Ok("repack") => {
					book = Xlsx.open(Path.read_bytes!(input)?, {})?
					Path.write_bytes!(output, book.to_bytes())
				}
				Ok("rewrite") => rewrite!(input, output)
				Ok("repack-stream") => {
					book = Xlsx.open(Path.read_bytes!(input)?, {})?
					File.with_writer!(
						output,
						Truncate,
						{},
						|file| {
							for chunk in book.chunks() {
								file.write_bytes!(chunk)?
							}
							Ok({})
						},
					)
				}
				_ => Err(InvalidOracleArguments)
			}
		}
		_ => Err(InvalidOracleArguments)
	}
}

snapshot! = |input| {
	book = Xlsx.open(Path.read_bytes!(input)?, {})?
	Stdout.line!("roc-xlsx-snapshot/3")?
	for sheet in book.sheets() {
		visibility = match sheet.visibility() {
			Visible => "visible"
			Hidden => "hidden"
			VeryHidden => "veryHidden"
		}
		Stdout.line!(str_line(["S", hex(sheet.name()), visibility]))?
		var $rows = []
		for result in sheet.rows() {
			$rows = $rows.append(result?)
		}
		rows = $rows
		if rows != sheet.read_rows()? {
			return Err(RowAPIDisagreement)
		}
		# Sheet names are unique, so a lookup by name finds the same rows.
		if rows != book.sheet(sheet.name())?.read_rows()? {
			return Err(SheetLookupDisagreement)
		}
		for row in rows {
			Stdout.line!(str_line(["R", row.number.to_str()]))?
			for cell in row.cells {
				cell_line!(row.number, cell)?
			}
		}
	}
	Ok({})
}

cell_line! : U32, Xlsx.Cell => Try({}, _)
cell_line! = |row, cell| {
	{ kind, value } = match cell.value {
		Blank => { kind: "blank", value: "" }
		Text(text) => { kind: "text", value: text }
		Number(number) => { kind: "number", value: number.to_str() }
		Boolean(boolean) => { kind: "boolean", value: if (boolean) "true" else "false" }
		Error(error) => { kind: "error", value: error_code(error) }
		IsoDate(text) => { kind: "isodate", value: text }
		DateTime(date_time) => {
			system = match date_time.system() {
				Date1900 => "1900"
				Date1904 => "1904"
			}
			parts = match date_time.parts() {
				Ok(p) => "${pad(p.year.to_u64(), 4)}-${pad(p.month.to_u64(), 2)}-${pad(p.day.to_u64(), 2)}T${pad(p.hour.to_u64(), 2)}:${pad(p.minute.to_u64(), 2)}:${pad(p.second.to_u64(), 2)}.${pad(p.millisecond.to_u64(), 3)}"
				Err(OutOfRange) => "none"
			}
			{ kind: "datetime", value: "${date_time.serial().to_str()} ${system} ${parts}" }
		}
	}
	reference = Xlsx.cell_reference({ row, column: cell.column })
	format = match cell.style.number_format() {
		Code(code) => "code:${hex(code)}"
		Builtin(id) => "builtin:${id.to_str()}"
	}
	Stdout.line!(str_line(["C", hex(reference), cell.column.to_str(), cell.style.xf_index().to_str(), format, kind, hex(value)]))?
	formula = match cell.formula {
		Constant => []
		Formula(text) => ["formula", hex(text)]
		SharedFormula({ group, role: Source({ text, range }) }) => ["shared", group.to_str(), hex(text), hex(range)]
		SharedFormula({ group, role: Member }) => ["shared", group.to_str()]
		ArrayFormula({ text, range }) => ["array", hex(text), hex(range)]
		DataTableFormula({ range, input }) => {
			named = |name, input_cell|
				match input_cell {
					Cell(text) => [name, hex(text), "0"]
					Deleted(text) => [name, hex(text), "1"]
				}
			inputs = match input {
				Row(input_cell) => named("row", input_cell)
				Column(input_cell) => named("column", input_cell)
				RowAndColumn(both) => named("row", both.row).concat(named("column", both.column))
			}
			["dataTable", hex(range)].concat(inputs)
		}
	}
	if formula.is_empty() {
		Ok({})
	} else {
		Stdout.line!(str_line(formula.prepend("F")))
	}
}

pad : U64, U64 -> Str
pad = |number, width| {
	digits = number.to_str()
	Str.repeat("0", width - digits.count_utf8_bytes().min(width)).concat(digits)
}

error_code : Xlsx.CellError -> Str
error_code = |error|
	match error {
		Null => "#NULL!"
		DivZero => "#DIV/0!"
		BadValue => "#VALUE!"
		BadRef => "#REF!"
		BadName => "#NAME?"
		BadNum => "#NUM!"
		NotAvailable => "#N/A"
		Other(code) => code
	}

str_line : List(Str) -> Str
str_line = |fields| Str.join_with(fields, "\t")

hex : Str -> Str
hex = |value| {
	bytes = value.to_utf8()
	encoded = bytes.fold(
		List.with_capacity(bytes.len() * 2),
		|acc, byte| acc.append(hex_digit(byte // 16)).append(hex_digit(byte % 16)),
	)
	Str.from_utf8_lossy(encoded)
}

hex_digit : U8 -> U8
hex_digit = |digit| if (digit < 10) ('0' + digit) else ('a' + digit - 10)

# Independently known in oracle/check.py: a sheet of text, written before
# a sheet of every other kind of value.
write_fixture! = |output| {
	texts = [["Item", "Note"], ["007", "  padded  "], ["🥝", "José & 李"], ["=1+1", "a\nb"], ["_x0041_", "a\rb"], ["", "a\u(7)b"]]
	date = |parts| Xlsx.DateTime.from_parts(parts).map_err(|_| InvalidFixtureDate)
	small = Xlsx.Number.from_f64(-6.25e-7) ? |_| InvalidFixtureNumber
	typed = [
		[Text("Kind"), Text("Value")],
		[Text("integer"), Number(95)],
		[Text("decimal"), Number(Xlsx.Number.from_dec(0.1))],
		[Text("small"), Number(small)],
		[Text("boolean"), Boolean(Bool.True)],
		[Text("error"), Error(DivZero)],
		[Text("date"), DateTime(date({ year: 2025, month: 2, day: 3 })?)],
		[Text("date and time"), DateTime(date({ year: 2025, month: 2, day: 3, hour: 12, minute: 45, second: 30, millisecond: 250 })?)],
		[Text("leap day 1900"), DateTime(date({ year: 1900, month: 2, day: 29 })?)],
		[Text("iso date"), IsoDate("2025-02-03T12:45:00")],
		[Text("blank then text"), Blank, Text("after")],
	]
	bytes = Xlsx.create([{ name: "Text", rows: texts.map(|row| row.map(|text| Text(text))) }, { name: "Typed", rows: typed }])?
	Path.write_bytes!(output, bytes)
}

# Write every sheet's rows back through an edit, then save.
rewrite! = |input, output| {
	var $book = Xlsx.open(Path.read_bytes!(input)?, {})?
	for name in $book.sheets().map(|sheet| sheet.name()) {
		sheet = $book.sheet(name)?
		# A sheet without a worksheet part, which Excel opens empty, has no
		# rows to replace.
		$book = match sheet.with_rows(sheet.read_rows()?) {
			Ok(edited) => edited
			Err(MissingWorksheet(_)) => $book
			Err(error) => return Err(error)
		}
	}
	Path.write_bytes!(output, $book.to_bytes())
}
