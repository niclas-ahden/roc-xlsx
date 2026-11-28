app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	xlsx: "../../package/main.roc",
}

import pf.File
import pf.OsStr
import pf.Path
import pf.Stdout
import xlsx.Archive
import xlsx.Reader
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
					book = Reader.open(Path.read_bytes!(input)?)?
					archive = Reader.archive(book)
					Path.write_bytes!(output, Archive.repack(archive)?)
				}
				Ok("repack-stream") => {
					book = Reader.open(Path.read_bytes!(input)?)?
					archive = Reader.archive(book)
					stream_archive!(output, Archive.writer(archive))
				}
				_ => Err(InvalidOracleArguments)
			}
		}
		_ => Err(InvalidOracleArguments)
	}
}

stream_archive! = |output, initial| {
	File.with_writer!(
		output,
		Truncate,
		{},
		|file| {
			var $writer = initial
			while Bool.True {
				match Archive.next($writer)? {
					Chunk(chunk) => {
						file.write_bytes!(chunk.bytes)?
						$writer = chunk.writer
					}
					Finished(directory) => return file.write_bytes!(directory)
				}
			}
		},
	)
}

snapshot! = |input| {
	book = Reader.open(Path.read_bytes!(input)?)?
	Stdout.line!("roc-xlsx-snapshot/1")?
	epoch = match book.date_system() {
		Date1900 => "1900"
		Date1904 => "1904"
	}
	Stdout.line!(str_line(["D", epoch]))?
	for sheet in book.sheets() {
		visibility = match sheet.visibility {
			Visible => "visible"
			Hidden => "hidden"
			VeryHidden => "veryHidden"
		}
		Stdout.line!(str_line(["S", hex(sheet.name), hex(sheet.path), visibility]))?
		rows = book.fold_rows(sheet, List.with_capacity(0), |acc, row| acc.append(row))?
		if rows != book.read_rows(sheet)? {
			return Err(RowAPIDisagreement)
		}
		for row in rows {
			Stdout.line!(str_line(["R", row.number.to_str()]))?
			for cell in row.cells {
				cell_line!(cell)?
			}
		}
	}
	Ok({})
}

cell_line! : Reader.Cell => Try({}, _)
cell_line! = |cell| {
	{ kind, value } = match cell.value {
		Blank => { kind: "blank", value: "" }
		Text(text) => { kind: "text", value: text }
		Number(text) => { kind: "number", value: text }
		Boolean(boolean) => { kind: "boolean", value: if (boolean) "true" else "false" }
		Error(text) => { kind: "error", value: text }
		Date(text) => { kind: "date", value: text }
	}
	style = match cell.style {
		NoStyle => ""
		Style(index) => index.to_str()
	}
	{ formula_kind, formula_text, attributes } = match cell.formula {
		NoFormula => { formula_kind: "none", formula_text: "", attributes: [] }
		Formula(formula) => { formula_kind: "formula", formula_text: formula.text, attributes: formula.attributes }
	}
	Stdout.line!(
		str_line([
			"C",
			hex(cell.reference),
			cell.column.to_str(),
			style,
			kind,
			hex(value),
			formula_kind,
			hex(formula_text),
		]),
	)?
	for attribute in attributes {
		Stdout.line!(str_line(["F", hex(attribute.name), hex(attribute.value)]))?
	}
	Ok({})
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

write_fixture! = |output| {
	bytes = Xlsx.create({
		headers: ["Item", "Note"],
		rows: [
			["007", "  padded  "],
			["🥝", "José & 李"],
			["=1+1", "a\nb"],
			["_x0041_", "a\rb"],
			["", "a\u(7)b"],
		],
	})
	Path.write_bytes!(output, bytes)
}
