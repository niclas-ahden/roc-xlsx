app [target] {
	fuzz: platform "https://github.com/lukewilliamboswell/roc-fuzz/releases/download/0.8.0/BUNcJDHxCd7xLVSe3WBioyXqR6tm1MqXwzwGgtnmqK43.tar.zst",
	xlsx: "../../package/main.roc",
	zip: "https://github.com/lukewilliamboswell/roc-zip/releases/download/0.3.0-rc5/2q3JUnEiL7N5i3cCNq4keScCxg8jgnLxVPJydRnXrr5L.tar.zst",
}

import fuzz.Fuzz
import xlsx.Xlsx
import zip.Zip

## The writer and the row editor, checked against a reference model.
##
## Bytes decode into up to three sheets of typed values and an edit of one
## of them. Names are valid and invalid; values are text of arbitrary
## Unicode, control characters, carriage returns, literal `_xHHHH_` and the
## scalars either side of the surrogates; numbers from decimals and doubles,
## extremes included; booleans; error codes; dates and times across their
## range, day 0, 1900-02-29 and 9999-12-31 23:59:59.999 among them; ISO 8601
## dates, well-formed and not; and blank gaps.
##
## - The model predicts whether `Xlsx.create` succeeds and, if not, its
##   error: no sheets; else, sheet by sheet in order, the name's first
##   problem by the rules create's documentation gives, in the order it
##   gives them, or the name repeating an earlier one without regard to
##   ASCII case; else, sheet by sheet and in row-major order, the first cell
##   whose row or column is past Excel's grid, whose text is longer than
##   32,767 UTF-16 units, or whose ISO date is malformed. A date's parts and
##   a double are predicted valid or not too, against `from_parts` and
##   `from_f64`.
## - A created workbook reopens with its sheets in order and every value
##   that is not blank at its row and column, blanks absent; dates carry
##   `yyyy-mm-dd` for whole days and `yyyy-mm-dd hh:mm:ss` otherwise, and
##   other values the default format. Creating twice gives the same bytes.
## - The edit deletes and inserts cells and rows, renumbers rows, changes
##   values, sets formulas of every kind and restyles cells with the styles
##   the workbook's cells have, or with a style from another workbook that
##   this one lacks. `with_rows` succeeds exactly when the model says the
##   rows are valid, and otherwise returns the error the model predicts.
##   The edited sheet reads back the edited rows, both from the edited
##   workbook and after saving and reopening it; a date read as a number
##   or a number read as a date follows the cell's format. The other sheets
##   read as before, and every part but the workbook and one worksheet keeps
##   its bytes. Editing a sheet with the rows just read leaves them as they
##   were, `to_bytes` is the concatenated `chunks`.
##
## The model never calls the package's checks: it spells references and
## dates itself and counts UTF-16 units from the UTF-8 bytes.
##
## Allocation ratchets, which only ever move down: `create` and
## `with_rows` allocate at most linearly in their input, and the declared
## examples no more than when their ceilings were set. Raising a ceiling
## needs its cause recorded in the pull request.
##
##     roc test fuzz/edit_roundtrip/main.roc
##     roc build --fuzz fuzz/edit_roundtrip/main.roc --output=edit
##     ./edit check && ./edit run corpus --time=60
test! : Input => Fuzz.Outcome
test! = |input| {
	if input == Declared("edit-many-merges") {
		check_outside_rows!()
		return Fuzz.keep
	}
	scenario = scenario_of(input)
	sheets = scenario.sheets
	check_scalars(sheets)
	values = sheets.map(|sheet| { name: sheet.name, rows: sheet.rows.map(|row| row.map(to_value)) })
	{ value: created, stats: create_stats } = Fuzz.measure!("create", || create(values))
	if allocations(create_stats) > create_ceiling(input, sheets) {
		crash "create allocated ${allocations(create_stats).to_str()} times, more than its ceiling"
	}
	if create(values) != created {
		crash "creating the same sheets twice disagreed"
	}
	match (created, predict_create(sheets)) {
		(Err(actual), Err(predicted)) =>
			if actual != predicted {
				crash "create failed with ${Str.inspect(actual)}, not the predicted ${Str.inspect(predicted)}"
			} else {
				Fuzz.mark!(create_event(actual))
			}
		(Ok(_), Err(predicted)) => crash "create succeeded where the model predicts ${Str.inspect(predicted)}"
		(Err(actual), Ok({})) => crash "create failed with ${Str.inspect(actual)} where the model predicts success"
		(Ok(bytes), Ok({})) => {
			workbook = open(bytes) ?? crash "a created workbook does not open"
			check_created(workbook, sheets)
			Fuzz.mark!("create wrote a workbook")
			check_edit!(input, bytes, workbook, sheets, scenario.edit)
		}
	}
	Fuzz.keep
}

## The edit of a created workbook, and the checks on what it gives.
check_edit! : Input, List(U8), Xlsx.Workbook, List(GenSheet), EditPlan => {}
check_edit! = |input, bytes, workbook, sheets, plan| {
	index = plan.sheet % sheets.len()
	name = (sheets.get(index) ?? crash "the edited sheet exists").name
	before = all_rows(workbook)
	original = before.get(index) ?? crash "the edited sheet has rows"
	identity(workbook, name, original)
	pool = style_pool(before)
	rows = plan.ops.fold(original.map(model_row), |current, op| apply(current, op, pool))
	replacement = rows.map(written_row)
	{ value: edited, stats: edit_stats } = Fuzz.measure!("with_rows", || with_rows(workbook, name, replacement))
	if allocations(edit_stats) > edit_ceiling(input, original, rows) {
		crash "with_rows allocated ${allocations(edit_stats).to_str()} times, more than its ceiling"
	}
	match (edited, predict_edit(name, rows)) {
		(Err(actual), Err(predicted)) =>
			if actual != predicted {
				crash "with_rows failed with ${Str.inspect(actual)}, not the predicted ${Str.inspect(predicted)}"
			} else {
				Fuzz.mark!(edit_event(actual))
			}
		(Ok(_), Err(predicted)) => crash "with_rows succeeded where the model predicts ${Str.inspect(predicted)}"
		(Err(actual), Ok({})) => crash "with_rows failed with ${Str.inspect(actual)} where the model predicts success"
		(Ok(result), Ok({})) => {
			expected = rows.map(expected_row)
			if !matches_rows(expected, sheet_rows(result, name)) {
				crash "the edited workbook does not read back the edited rows"
			}
			saved = save(result)
			if concatenated(result) != saved {
				crash "the chunks of an edited workbook are not the bytes of to_bytes"
			}
			reopened = open(saved) ?? crash "an edited workbook does not open"
			if sheet_names(reopened) != sheets.map(|sheet| sheet.name) {
				crash "an edited workbook has different sheets"
			}
			after = all_rows(reopened)
			if !matches_rows(expected, after.get(index) ?? []) {
				crash "a saved edited workbook does not read back the edited rows"
			}
			if before.len() != after.len() or !others_untouched(before, after, index) {
				crash "an edit changed another sheet's rows"
			}
			if !only_edited_parts(bytes, saved) {
				crash "an edit changed a part other than the workbook and one worksheet"
			}
			identity(reopened, name, after.get(index) ?? [])
			Fuzz.mark!(if (plan.ops.is_empty()) "with_rows wrote the rows as read" else "with_rows wrote edited rows")
		}
	}
}

## The event of a refusal, named for its tag and reason.
create_event : Xlsx.CreateError -> Str
create_event = |error|
	match error {
		NoSheets => "create refused no sheets"
		InvalidSheetName({ problem, .. }) =>
			match problem {
				Empty => "create refused an empty name"
				TooLong => "create refused a long name"
				ForbiddenCharacter(_) => "create refused a forbidden character"
				EdgeApostrophe => "create refused an edge apostrophe"
				Reserved => "create refused a reserved name"
			}
		DuplicateSheetName(_) => "create refused a repeated name"
		UnwritableRow(_) => "create refused a row"
		UnwritableCell({ reason, .. }) =>
			match reason {
				Column => "create refused a column"
				TextTooLong => "create refused long text"
				IsoDate => "create refused an ISO date"
				ErrorCode => "create refused an error code"
			}
	}

edit_event : Xlsx.EditError -> Str
edit_event = |error|
	match error {
		UnwritableRow({ reason: Number, .. }) => "with_rows refused a row number"
		UnwritableRow({ reason: Order, .. }) => "with_rows refused a row order"
		UnwritableCell({ reason, .. }) =>
			match reason {
				Column => "with_rows refused a column"
				Order => "with_rows refused a cell order"
				Style => "with_rows refused a style"
				TextTooLong => "with_rows refused long text"
				IsoDate => "with_rows refused an ISO date"
				ErrorCode => "with_rows refused an error code"
				Formula => "with_rows refused a formula"
			}
		Unreadable(_) => "with_rows could not read the sheet"
	}

## Writing a sheet's rows back as read leaves them as they were.
identity : Xlsx.Workbook, Str, List(Xlsx.Row) => {}
identity = |workbook, name, rows| {
	same = with_rows(workbook, name, rows) ?? crash "editing a sheet with the rows just read failed"
	if !matches_rows(rows.map(exact_row), sheet_rows(same, name)) {
		crash "editing a sheet with the rows just read changed them"
	}
}

## Every sheet but the edited one reads as before.
others_untouched : List(List(Xlsx.Row)), List(List(Xlsx.Row)), U64 -> Bool
others_untouched = |before, after, edited|
	before
		.map_with_index(|rows, index| index == edited or matches_rows(rows.map(exact_row), after.get(index) ?? []))
		.all(|same| same)

# ── Adapter: every call into roc-xlsx is in this section. ────────────────

create : List({ name : Str, rows : List(List(Xlsx.Value)) }) -> Try(List(U8), Xlsx.CreateError)
create = |sheets| Xlsx.create(sheets)

open : List(U8) -> Try(Xlsx.Workbook, Xlsx.OpenError)
open = |bytes| Xlsx.open(bytes, {})

save : Xlsx.Workbook -> List(U8)
save = |workbook| workbook.to_bytes()

concatenated : Xlsx.Workbook -> List(U8)
concatenated = |workbook| Iter.fold(workbook.chunks(), [], List.concat)

sheet_names : Xlsx.Workbook -> List(Str)
sheet_names = |workbook| workbook.sheets().map(|sheet| sheet.name())

## Every sheet's rows, in order.
all_rows : Xlsx.Workbook -> List(List(Xlsx.Row))
all_rows = |workbook| workbook.sheets().map(|sheet| sheet.read_rows() ?? crash "a sheet's rows do not read: ${Str.inspect(sheet.read_rows())}")

## The rows of the sheet with this name, looked up by name.
sheet_rows : Xlsx.Workbook, Str -> List(Xlsx.Row)
sheet_rows = |workbook, name| {
	sheet = workbook.sheet(name) ?? crash "the sheet is missing"
	sheet.read_rows() ?? crash "the sheet's rows do not read: ${Str.inspect(sheet.read_rows())}"
}

with_rows : Xlsx.Workbook, Str, List(Xlsx.Row) -> Try(Xlsx.Workbook, Xlsx.EditError)
with_rows = |workbook, name, rows| {
	sheet = workbook.sheet(name) ?? crash "the sheet to edit is missing"
	sheet.with_rows(rows)
}

## A generated value as the package's value. Parts that make no date and
## doubles that are not finite give blanks, and the model predicts which.
to_value : Gen -> Xlsx.Value
to_value = |gen|
	match gen {
		Blank => Blank
		Text(text) => Text(text)
		Decimal(dec) => Number(Xlsx.Number.from_dec(dec))
		Double(double) =>
			match Xlsx.Number.from_f64(double) {
				Ok(number) => Number(number)
				Err(NotFinite) => Blank
			}
		Boolean(bool) => Boolean(bool)
		Error(error) => Error(error)
		Date(parts) =>
			match Xlsx.DateTime.from_parts(date_parts(parts)) {
				Ok(date_time) => DateTime(date_time)
				Err(OutOfRange) => Blank
			}
		IsoDate({ text, .. }) => IsoDate(text)
	}

date_parts : Parts -> Xlsx.DateParts
date_parts = |p| { year: p.year, month: p.month, day: p.day, hour: p.hour, minute: p.minute, second: p.second, millisecond: p.millisecond }

## `from_parts` and `from_f64` succeed exactly when the model says.
check_scalars : List(GenSheet) => {}
check_scalars = |sheets| {
	for sheet in sheets {
		for row in sheet.rows {
			for gen in row {
				match gen {
					Date(parts) =>
						if Xlsx.DateTime.from_parts(date_parts(parts)).is_ok() != valid_parts(parts) {
							crash "from_parts disagrees with the model on ${Str.inspect(parts)}"
						}
					Double(double) =>
						if Xlsx.Number.from_f64(double).is_ok() != double.is_finite() {
							crash "from_f64 disagrees with the model on a double"
						}
					_ => {}
				}
			}
		}
	}
}

## A created workbook holds the sheets, values and formats the model
## predicts.
check_created : Xlsx.Workbook, List(GenSheet) -> {}
check_created = |workbook, sheets| {
	if sheet_names(workbook) != sheets.map(|sheet| sheet.name) {
		crash "a created workbook has other sheets"
	}
	for (gen, sheet) in List.map2(sheets, workbook.sheets(), |a, b| (a, b)) {
		rows = sheet.read_rows() ?? crash "a created sheet's rows do not read"
		expected = created_rows(gen.rows)
		if rows.len() != expected.len() {
			crash "a created sheet has ${rows.len().to_str()} rows, not ${expected.len().to_str()}"
		}
		for (want, got) in List.map2(expected, rows, |a, b| (a, b)) {
			if want.number != got.number or want.cells.len() != got.cells.len() {
				crash "a created sheet has other rows or cells than its values"
			}
			for ((column, value), cell) in List.map2(want.cells, got.cells, |a, b| (a, b)) {
				if cell.column != column or cell.formula != Constant or !created_value(value, cell) {
					crash "a created cell does not hold its value: ${Str.inspect(value)} became ${Str.inspect(cell)}"
				}
			}
		}
	}
}

## A created cell's value and format.
created_value : Gen, Xlsx.Cell -> Bool
created_value = |gen, cell| {
	format = cell.style.number_format()
	match (gen, cell.value) {
		(Text(a), Text(b)) => a == b and format == Code("General")
		(Decimal(a), Number(b)) => b.to_dec() == Ok(a) and format == Code("General")
		(Double(a), Number(b)) => b.to_f64() == a and format == Code("General")
		(Boolean(a), Boolean(b)) => a == b and format == Code("General")
		(Error(a), Error(b)) => a == b and format == Code("General")
		(IsoDate(a), IsoDate(b)) => a.text == b and format == Code("General")
		(Date(a), DateTime(b)) =>
			b.system() == Date1900
				and same_parts(a, b.parts())
				and format == Code(if (is_midnight(a)) "yyyy-mm-dd" else "yyyy-mm-dd hh:mm:ss")
		_ => Bool.False
	}
}

same_parts : Parts, Try(Xlsx.DateParts, [OutOfRange]) -> Bool
same_parts = |want, got|
	match got {
		Ok(p) => p.year == want.year and p.month == want.month and p.day == want.day and p.hour == want.hour and p.minute == want.minute and p.second == want.second and p.millisecond == want.millisecond
		Err(_) => Bool.False
	}

# ── Checks through roc-zip. ──────────────────────────────────────────────

## The saved archive has the created one's entries in order, and all but
## the workbook part and at most one worksheet hold the same bytes.
only_edited_parts : List(U8), List(U8) -> Bool
only_edited_parts = |before, after|
	match (Zip.entries(before), Zip.entries(after)) {
		(Ok(a), Ok(b)) => {
			changed = List.map2(a, b, |x, y| if (x.path == y.path and Zip.extract_entry(before, x, {}) == Zip.extract_entry(after, y, {})) [] else [x.path]).join()
			a.map(|entry| entry.path) == b.map(|entry| entry.path)
				and changed.contains("xl/workbook.xml")
				and changed.drop_if(|path| path == "xl/workbook.xml").len() <= 1
				and changed.all(|path| path == "xl/workbook.xml" or path.starts_with("xl/worksheets/"))
		}
		_ => Bool.False
	}

## A worksheet of one row followed by many merged ranges, as a workbook.
## An edit replaces the row; the ranges are outside it.
merged_workbook : U64 -> List(U8)
merged_workbook = |count| {
	sheet_ns = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
	office_ns = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
	package_ns = "http://schemas.openxmlformats.org/package/2006/relationships"
	merges = List.repeat({}, count).map_with_index(|_, index| "<mergeCell ref='A${(index * 2 + 2).to_str()}:B${(index * 2 + 2).to_str()}'/>")
	parts = [
		{ path: "[Content_Types].xml", content: "<Types xmlns='http://schemas.openxmlformats.org/package/2006/content-types'/>".to_utf8() },
		{ path: "_rels/.rels", content: "<Relationships xmlns='${package_ns}'><Relationship Id='r1' Type='${office_ns}/officeDocument' Target='xl/workbook.xml'/></Relationships>".to_utf8() },
		{ path: "xl/workbook.xml", content: "<workbook xmlns='${sheet_ns}' xmlns:r='${office_ns}'><sheets><sheet name='Data' sheetId='1' r:id='r1'/></sheets></workbook>".to_utf8() },
		{ path: "xl/_rels/workbook.xml.rels", content: "<Relationships xmlns='${package_ns}'><Relationship Id='r1' Type='${office_ns}/worksheet' Target='worksheets/sheet1.xml'/></Relationships>".to_utf8() },
		{ path: "xl/worksheets/sheet1.xml", content: "<worksheet xmlns='${sheet_ns}'><sheetData><row r='1'><c r='A1'><v>1</v></c></row></sheetData><mergeCells count='${count.to_str()}'>${Str.join_with(merges, "")}</mergeCells></worksheet>".to_utf8() },
	]
	Zip.create(parts, None) ?? crash "merged_workbook: the part names are valid"
}

## An edit's cost grows with the worksheet, not with its square. Rewriting
## a sheet with many elements outside its rows once copied a growing list
## for each of them, taking minutes on a 7 MB sheet; the bytes an edit
## requests stay within a constant times the worksheet's size.
check_outside_rows! : () => {}
check_outside_rows! = || {
	count = 4_000
	bytes = merged_workbook(count)
	workbook = open(bytes) ?? crash "the merged workbook does not open"
	rows = sheet_rows(workbook, "Data")
	{ value: edited, stats } = Fuzz.measure!("with_rows", || with_rows(workbook, "Data", rows))
	worksheet_bytes = 120 + 40 * count
	if stats.requested_bytes > 64 * worksheet_bytes + 65_536 {
		crash "with_rows requested ${stats.requested_bytes.to_str()} bytes for a ${worksheet_bytes.to_str()}-byte worksheet, more than its linear ceiling"
	}
	match edited {
		Ok(result) => if (sheet_rows(result, "Data") != rows) crash "an edit of a merged sheet changed its rows" else {}
		Err(error) => crash "an edit of a merged sheet failed: ${Str.inspect(error)}"
	}
	Fuzz.mark!("with_rows kept its cost linear outside the rows")
}

## A workbook whose one cell has cell format 7, which created workbooks,
## with their three formats, lack.
foreign_workbook : List(U8)
foreign_workbook = {
	sheet_ns = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
	office_ns = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
	package_ns = "http://schemas.openxmlformats.org/package/2006/relationships"
	xf = "<xf numFmtId='0' fontId='0' fillId='0' borderId='0'/>"
	parts = [
		{ path: "[Content_Types].xml", content: "<Types xmlns='http://schemas.openxmlformats.org/package/2006/content-types'/>".to_utf8() },
		{ path: "_rels/.rels", content: "<Relationships xmlns='${package_ns}'><Relationship Id='r1' Type='${office_ns}/officeDocument' Target='xl/workbook.xml'/></Relationships>".to_utf8() },
		{ path: "xl/workbook.xml", content: "<workbook xmlns='${sheet_ns}' xmlns:r='${office_ns}'><sheets><sheet name='Data' sheetId='1' r:id='r1'/></sheets></workbook>".to_utf8() },
		{ path: "xl/_rels/workbook.xml.rels", content: "<Relationships xmlns='${package_ns}'><Relationship Id='r1' Type='${office_ns}/worksheet' Target='worksheets/sheet1.xml'/><Relationship Id='r2' Type='${office_ns}/styles' Target='styles.xml'/></Relationships>".to_utf8() },
		{ path: "xl/styles.xml", content: "<styleSheet xmlns='${sheet_ns}'><cellXfs count='8'>${Str.repeat(xf, 8)}</cellXfs></styleSheet>".to_utf8() },
		{ path: "xl/worksheets/sheet1.xml", content: "<worksheet xmlns='${sheet_ns}'><sheetData><row r='1'><c r='A1' s='7'><v>1</v></c></row></sheetData></worksheet>".to_utf8() },
	]
	Zip.create(parts, None) ?? crash "foreign_workbook: the part names are valid"
}

## The style of the foreign workbook's cell.
foreign_style : () -> Xlsx.Style
foreign_style = || {
	workbook = open(foreign_workbook) ?? crash "the foreign workbook does not open"
	rows = all_rows(workbook).first() ?? []
	cell = rows.first().map_ok(|row| row.cells).ok_or([]).first() ?? crash "the foreign workbook has no cell"
	cell.style
}

## The styles of a created workbook's three cell formats, from a workbook
## created with a text, a date and a date and time.
created_styles : () -> List(Xlsx.Style)
created_styles = || {
	day = Xlsx.DateTime.from_parts({ year: 2025, month: 2, day: 3 }) ?? crash "a date"
	moment = Xlsx.DateTime.from_parts({ year: 2025, month: 2, day: 3, hour: 12 }) ?? crash "a date and time"
	bytes = create([{ name: "Styles", rows: [[Text("x"), DateTime(day), DateTime(moment)]] }]) ?? crash "the styles workbook"
	workbook = open(bytes) ?? crash "the styles workbook does not open"
	all_rows(workbook).join().map(|row| row.cells.map(|cell| cell.style)).join()
}

# ── The reference model. ─────────────────────────────────────────────────

max_row : U64
max_row = 1_048_576

max_column : U64
max_column = 16_384

max_text : U64
max_text = 32_767

max_name : U64
max_name = 31

## A generated value. `Date` parts may make no date; the model knows which.
Gen : [
	Blank,
	Text(Str),
	Decimal(Dec),
	Double(F64),
	Boolean(Bool),
	Error(Xlsx.CellError),
	Date(Parts),
	IsoDate({ text : Str, valid : Bool }),
]

Parts : { year : U16, month : U8, day : U8, hour : U8, minute : U8, second : U8, millisecond : U16 }

GenSheet : { name : Str, rows : List(List(Gen)) }

## Whether a value is written: blanks, parts that make no date and doubles
## that are not finite are not.
is_written : Gen -> Bool
is_written = |gen|
	match gen {
		Blank => Bool.False
		Date(parts) => valid_parts(parts)
		Double(double) => double.is_finite()
		_ => Bool.True
	}

## From 1900-01-00 to 9999-12-31, with Excel's 1900-02-29, at a time of
## day within its fields' ranges.
valid_parts : Parts -> Bool
valid_parts = |p| {
	time = p.hour <= 23 and p.minute <= 59 and p.second <= 59 and p.millisecond <= 999
	date =
		(p.year == 1900 and p.month == 1 and p.day == 0)
			or (p.year == 1900 and p.month == 2 and p.day == 29)
			or (p.year >= 1900 and p.year <= 9999 and p.month >= 1 and p.month <= 12 and p.day >= 1 and p.day <= month_days(p.year, p.month))
	time and date
}

is_midnight : Parts -> Bool
is_midnight = |p| p.hour == 0 and p.minute == 0 and p.second == 0 and p.millisecond == 0

month_days : U16, U8 -> U8
month_days = |year, month|
	match month {
		2 => if (year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)) 29 else 28
		4 | 6 | 9 | 11 => 30
		_ => 31
	}

## UTF-16 units: one for each scalar, two for those beyond the BMP. Counted
## from the UTF-8 bytes: every byte but a continuation starts a scalar, and
## a four-byte lead starts one that takes two units.
utf16_units : Str -> U64
utf16_units = |text|
	text.to_utf8().fold(
		0,
		|count, byte|
			if byte >= 0xF0 {
				count + 2
			} else if byte >= 0x80 and byte < 0xC0 {
				count
			} else {
				count + 1
			},
	)

## The scalars of a string, decoded from its UTF-8.
scalars : Str -> List(U32)
scalars = |text| {
	var $out = []
	for byte in text.to_utf8() {
		b = byte.to_u32()
		$out =
			if b >= 0x80 and b < 0xC0 {
				match $out.last() {
					Ok(lead) => $out.drop_last(1).append(lead * 64 + (b - 0x80))
					Err(_) => $out
				}
			} else if b >= 0xF0 {
				$out.append(b - 0xF0)
			} else if b >= 0xE0 {
				$out.append(b - 0xE0)
			} else if b >= 0xC0 {
				$out.append(b - 0xC0)
			} else {
				$out.append(b)
			}
	}
	$out
}

## A scalar's UTF-8 bytes.
utf8 : U32 -> List(U8)
utf8 = |cp| {
	tail = |shift| (0x80 + (cp // shift) % 64).to_u8_wrap()
	if cp < 0x80 {
		[cp.to_u8_wrap()]
	} else if cp < 0x800 {
		[(0xC0 + cp // 64).to_u8_wrap(), tail(1)]
	} else if cp < 0x10000 {
		[(0xE0 + cp // 4096).to_u8_wrap(), tail(64), tail(1)]
	} else {
		[(0xF0 + cp // 262_144).to_u8_wrap(), tail(4096), tail(64), tail(1)]
	}
}

ascii_lower : Str -> Str
ascii_lower = |text| Str.from_utf8_lossy(text.to_utf8().map(|b| if (b >= 'A' and b <= 'Z') b + 32 else b))

## The documented sheet name rules, in the order the documentation gives
## them: 1 to 31 characters, counted as Excel counts them in UTF-16 units;
## none of `: \ / ? * [ ]` or a control character, the first such reported;
## no apostrophe at either end; not History, in any ASCII case.
name_problem : Str -> Try({}, [Empty, TooLong, ForbiddenCharacter(Str), EdgeApostrophe, Reserved])
name_problem = |name| {
	if name.is_empty() {
		return Err(Empty)
	}
	if utf16_units(name) > max_name {
		return Err(TooLong)
	}
	forbidden = ":\\/?*[]".to_utf8().map(|b| b.to_u32())
	for cp in scalars(name) {
		# Unicode's control characters, Cc: C0, DEL and C1.
		if cp < 0x20 or (cp >= 0x7F and cp <= 0x9F) or forbidden.contains(cp) {
			return Err(ForbiddenCharacter(Str.from_utf8_lossy(utf8(cp))))
		}
	}
	if name.starts_with("'") or name.ends_with("'") {
		return Err(EdgeApostrophe)
	}
	if ascii_lower(name) == "history" {
		return Err(Reserved)
	}
	Ok({})
}

## The error `create` returns, if any. Names are checked sheet by sheet, a
## sheet's own problems before a repeat of an earlier name; then cells.
## The documentation does not give this order. It is not "every invalid
## name, then repeats": `[Data, DATA, a:b]` is refused for repeating `Data`.
predict_create : List(GenSheet) -> Try({}, Xlsx.CreateError)
predict_create = |sheets| {
	if sheets.is_empty() {
		return Err(NoSheets)
	}
	var $seen = []
	for sheet in sheets {
		name_problem(sheet.name) ? |problem| InvalidSheetName({ name: sheet.name, problem })
		key = ascii_lower(sheet.name)
		if $seen.contains(key) {
			return Err(DuplicateSheetName(sheet.name))
		}
		$seen = $seen.append(key)
	}
	for sheet in sheets {
		var $row = 0.U64
		for values in sheet.rows {
			$row = $row + 1
			var $column = 0.U64
			for gen in values {
				$column = $column + 1
				if is_written(gen) {
					if $row > max_row {
						return Err(UnwritableRow({ sheet: sheet.name, number: $row, reason: Number }))
					}
					if $column > max_column {
						return Err(UnwritableCell({ sheet: sheet.name, row: $row, column: $column, reason: Column }))
					}
					match value_problem(gen) {
						Ok({}) => {}
						Err(TextTooLong) => return Err(UnwritableCell({ sheet: sheet.name, row: $row, column: $column, reason: TextTooLong }))
						Err(IsoDate) => return Err(UnwritableCell({ sheet: sheet.name, row: $row, column: $column, reason: IsoDate }))
						Err(ErrorCode) => return Err(UnwritableCell({ sheet: sheet.name, row: $row, column: $column, reason: ErrorCode }))
					}
				}
			}
		}
	}
	Ok({})
}

value_problem : Gen -> Try({}, [TextTooLong, IsoDate, ErrorCode])
value_problem = |gen|
	match gen {
		Text(text) if utf16_units(text) > max_text => Err(TextTooLong)
		IsoDate({ valid, .. }) if !valid => Err(IsoDate)
		Error(Other(code)) if !is_writable_code(code) => Err(ErrorCode)
		_ => Ok({})
	}

## The rows a created sheet reads as: those with a written value, by
## number, each with its written values by column.
created_rows : List(List(Gen)) -> List({ number : U32, cells : List((U32, Gen)) })
created_rows = |rows|
	rows
		.map_with_index(
			|values, index| {
				number: (index + 1).to_u32_wrap(),
				cells: values.map_with_index(|gen, column| ((column + 1).to_u32_wrap(), gen)).keep_if(|(_, gen)| is_written(gen)),
			},
		)
		.keep_if(|row| !row.cells.is_empty())

# ── The model of an edit. ────────────────────────────────────────────────

## A cell of the edited rows, with what the model knows of it: whether its
## style is one the workbook has, its value's problem and whether its
## formula's references are well-formed.
MCell : { column : U32, value : Xlsx.Value, formula : Xlsx.Formula, style : Xlsx.Style, known_style : Bool, problem : Try({}, [TextTooLong, IsoDate, ErrorCode]), formula_ok : Bool }

MRow : { number : U32, cells : List(MCell) }

model_row : Xlsx.Row -> MRow
model_row = |row| {
	number: row.number,
	cells: row.cells.map(|cell| { column: cell.column, value: cell.value, formula: cell.formula, style: cell.style, known_style: Bool.True, problem: Ok({}), formula_ok: Bool.True }),
}

written_row : MRow -> Xlsx.Row
written_row = |row| { number: row.number, cells: row.cells.map(|cell| { column: cell.column, value: cell.value, formula: cell.formula, style: cell.style }) }

## A formula with whether its ranges and input cells are well-formed.
GenFormula : { formula : Xlsx.Formula, valid : Bool }

StylePick : [Pool(U64), Foreign]

## A row or column relative to the current ones, one already there, or a
## number as given.
Place : [After(U32), Existing(U64), Exactly(U32)]

Op : [
	DeleteCell({ row : U64, cell : U64 }),
	InsertCell({ row : U64, column : Place, value : Gen, formula : GenFormula, style : StylePick, appended : Bool }),
	DeleteRow(U64),
	InsertRow({ number : Place, appended : Bool }),
	SetValue({ row : U64, cell : U64, value : Gen }),
	SetFormula({ row : U64, cell : U64, formula : GenFormula }),
	SetStyle({ row : U64, cell : U64, style : StylePick }),
	Renumber({ row : U64, number : Place }),
]

EditPlan : { sheet : U64, ops : List(Op) }

## The styles an edit may use: those of the workbook's cells and the three
## every created workbook has, then the foreign one.
Pool : { known : List(Xlsx.Style), foreign : Xlsx.Style }

style_pool : List(List(Xlsx.Row)) -> Pool
style_pool = |sheets| {
	own = sheets.join().map(|row| row.cells.map(|cell| cell.style)).join()
	{ known: own.concat(created_styles()), foreign: foreign_style() }
}

pick_style : Pool, StylePick -> { style : Xlsx.Style, known_style : Bool }
pick_style = |pool, pick|
	match pick {
		Pool(n) => { style: pool.known.get(n % pool.known.len()) ?? pool.foreign, known_style: Bool.True }
		Foreign => { style: pool.foreign, known_style: Bool.False }
	}

place_number : Place, List(U32) -> U32
place_number = |place, existing|
	match place {
		After(gap) => (existing.max() ?? 0) + gap
		Existing(n) => existing.get(n % existing.len().max(1)) ?? 1
		Exactly(n) => n
	}

## A list with an item placed in order by a key, after any equal one, or
## appended.
placed : List(a), a, (a -> U32), Bool -> List(a)
placed = |items, item, key, appended|
	if appended {
		items.append(item)
	} else {
		at = items.find_first_index(|other| key(other) > key(item)) ?? items.len()
		items.insert(at, item) ?? items.append(item)
	}

update_cell : List(MRow), U64, U64, (MCell -> MCell) -> List(MRow)
update_cell = |rows, r, c, change|
	if rows.is_empty() {
		rows
	} else {
		at = r % rows.len()
		rows.update(at, |row| if (row.cells.is_empty()) row else { ..row, cells: row.cells.update(c % row.cells.len(), change) ?? row.cells }) ?? rows
	}

apply : List(MRow), Op, Pool -> List(MRow)
apply = |rows, op, pool|
	match op {
		DeleteCell({ row, cell }) =>
			if rows.is_empty() {
				rows
			} else {
				rows.update(row % rows.len(), |r| if (r.cells.is_empty()) r else { ..r, cells: r.cells.drop_at(cell % r.cells.len()) }) ?? rows
			}
		InsertCell({ row, column, value, formula, style, appended }) =>
			if rows.is_empty() {
				rows
			} else {
				{ style: chosen, known_style } = pick_style(pool, style)
				rows.update(
					row % rows.len(),
					|r| {
						new = { column: place_number(column, r.cells.map(|c| c.column)), value: to_value(value), formula: formula.formula, style: chosen, known_style, problem: value_problem(value), formula_ok: formula.valid }
						{ ..r, cells: placed(r.cells, new, |c| c.column, appended) }
					},
				) ?? rows
			}
		DeleteRow(row) => if (rows.is_empty()) rows else rows.drop_at(row % rows.len())
		InsertRow({ number, appended }) => placed(rows, { number: place_number(number, rows.map(|r| r.number)), cells: [] }, |r| r.number, appended)
		SetValue({ row, cell, value }) => update_cell(rows, row, cell, |c| { ..c, value: to_value(value), problem: value_problem(value) })
		SetFormula({ row, cell, formula }) => update_cell(rows, row, cell, |c| { ..c, formula: formula.formula, formula_ok: formula.valid })
		SetStyle({ row, cell, style }) => {
			{ style: chosen, known_style } = pick_style(pool, style)
			update_cell(rows, row, cell, |c| { ..c, style: chosen, known_style })
		}
		Renumber({ row, number }) =>
			if rows.is_empty() {
				rows
			} else {
				n = place_number(number, rows.map(|r| r.number))
				rows.update(row % rows.len(), |r| { ..r, number: n }) ?? rows
			}
	}

## The error `with_rows` returns, if any: rows in order, each one's number,
## then its cells in order, each one's column, style, value and formula.
predict_edit : Str, List(MRow) -> Try({}, Xlsx.EditError)
predict_edit = |sheet, rows| {
	var $previous = 0.U32
	for row in rows {
		number = row.number.to_u64()
		if row.number == 0 or number > max_row {
			return Err(UnwritableRow({ sheet, number, reason: Number }))
		}
		if row.number <= $previous {
			return Err(UnwritableRow({ sheet, number, reason: Order }))
		}
		$previous = row.number
		var $column = 0.U32
		for cell in row.cells {
			column = cell.column.to_u64()
			if cell.column == 0 or column > max_column {
				return Err(UnwritableCell({ sheet, row: number, column, reason: Column }))
			}
			if cell.column <= $column {
				return Err(UnwritableCell({ sheet, row: number, column, reason: Order }))
			}
			$column = cell.column
			if !cell.known_style {
				return Err(UnwritableCell({ sheet, row: number, column, reason: Style }))
			}
			match cell.problem {
				Ok({}) => {}
				Err(TextTooLong) => return Err(UnwritableCell({ sheet, row: number, column, reason: TextTooLong }))
				Err(IsoDate) => return Err(UnwritableCell({ sheet, row: number, column, reason: IsoDate }))
				Err(ErrorCode) => return Err(UnwritableCell({ sheet, row: number, column, reason: ErrorCode }))
			}
			if !cell.formula_ok {
				return Err(UnwritableCell({ sheet, row: number, column, reason: Formula }))
			}
		}
	}
	Ok({})
}

## What a cell reads back as. Excel stores a date as a number, so a cell's
## format decides which it is: a date written with the default format reads
## as its serial, and a number written with a date format as a date.
Expect : [Exactly(Xlsx.Value), AsNumber(Xlsx.Number), AsDate(Xlsx.Number)]

ExpectedRow : { number : U32, cells : List({ column : U32, value : Expect, formula : Xlsx.Formula, style : Xlsx.Style }) }

## The formats of a created workbook's dates and dates and times.
is_date_style : Xlsx.Style -> Bool
is_date_style = |style| [Code("yyyy-mm-dd"), Code("yyyy-mm-dd hh:mm:ss")].contains(style.number_format())

expected_row : MRow -> ExpectedRow
expected_row = |row| {
	number: row.number,
	cells: row.cells.map(
		|cell| {
			value = match cell.value {
				DateTime(date_time) if !is_date_style(cell.style) => AsNumber(date_time.serial())
				Number(number) if is_date_style(cell.style) => AsDate(number)
				other => Exactly(other)
			}
			{ column: cell.column, value, formula: cell.formula, style: cell.style }
		},
	),
}

exact_row : Xlsx.Row -> ExpectedRow
exact_row = |row| { number: row.number, cells: row.cells.map(|cell| { column: cell.column, value: Exactly(cell.value), formula: cell.formula, style: cell.style }) }

matches_rows : List(ExpectedRow), List(Xlsx.Row) -> Bool
matches_rows = |expected, actual|
	expected.len() == actual.len()
		and List.map2(
			expected,
			actual,
			|want, got|
				want.number == got.number
					and want.cells.len() == got.cells.len()
					and List.map2(want.cells, got.cells, |a, b| a.column == b.column and a.formula == b.formula and a.style.xf_index() == b.style.xf_index() and a.style.number_format() == b.style.number_format() and same_value(a.value, b.value)).all(|same| same),
		)
			.all(|same| same)

## Values are the same when they spell the same: numbers and serials as
## written, since the writer copies their spelling.
same_value : Expect, Xlsx.Value -> Bool
same_value = |want, got|
	match (want, got) {
		(Exactly(Number(a)), Number(b)) => a.to_str() == b.to_str()
		(Exactly(DateTime(a)), DateTime(b)) => a.serial().to_str() == b.serial().to_str() and a.system() == b.system()
		(AsNumber(a), Number(b)) => a.to_str() == b.to_str()
		(AsDate(a), DateTime(b)) => a.to_str() == b.serial().to_str() and b.system() == Date1900
		(Exactly(Text(a)), Text(b)) => a == b
		(Exactly(Boolean(a)), Boolean(b)) => a == b
		(Exactly(Error(a)), Error(b)) => a == b
		(Exactly(IsoDate(a)), IsoDate(b)) => a == b
		(Exactly(Blank), Blank) => Bool.True
		_ => Bool.False
	}

# ── References and ISO dates, spelled by the model. ──────────────────────

letters : U32 -> Str
letters = |column|
	if column == 0 {
		""
	} else {
		"${letters((column - 1) // 26)}${Str.from_utf8_lossy(['A' + ((column - 1) % 26).to_u8_wrap()])}"
	}

pad : U64, U64 -> Str
pad = |n, width| {
	digits = n.to_str()
	"${Str.repeat("0", width - digits.count_utf8_bytes().min(width))}${digits}"
}

expect utf16_units("a😀é日") == 5 and scalars("a😀é") == [0x61, 0x1F600, 0xE9]

expect [1, 26, 27, 702, 703, 16_384].map(letters) == ["A", "Z", "AA", "ZZ", "AAA", "XFD"]

expect pad(7, 4) == "0007" and pad(12_345, 4) == "12345"

## The documented rules, each in its place in the order.
expect
	name_problem("")
		== Err(Empty)
		and name_problem(Str.repeat("😀", 16)) == Err(TooLong)
		and name_problem("'a:b'") == Err(ForbiddenCharacter(":"))
		and name_problem("a\u(85)b") == Err(ForbiddenCharacter("\u(85)"))
		and name_problem("'History") == Err(EdgeApostrophe)
		and name_problem("hiSTory") == Err(Reserved)
		and name_problem(Str.repeat("😀", 15).concat("a")) == Ok({})

## A sheet's own problem comes before a repeat of an earlier name, and
## names come before cells.
expect {
	sheet = |name, rows| { name, rows }
	predict_create([sheet("Data", [[IsoDate({ text: "x", valid: Bool.False })]]), sheet("DATA", []), sheet("a:b", [])])
		== Err(DuplicateSheetName("DATA"))
		and predict_create([sheet("Data", [[Blank, IsoDate({ text: "x", valid: Bool.False })]]), sheet("é", []), sheet("É", [])]) == Err(UnwritableCell({ sheet: "Data", row: 1, column: 2, reason: IsoDate }))
}

## Excel's leap day and day 0 make dates; 1900-02-29 is no ISO date.
expect {
	at = |year, month, day| { year, month, day, hour: 0, minute: 0, second: 0, millisecond: 0 }
	valid_parts(at(1900, 1, 0)) and valid_parts(at(1900, 2, 29)) and !valid_parts(at(1901, 2, 29)) and !valid_parts(at(10_000, 1, 1)) and !valid_parts(at(1899, 12, 31))
}

## The empty input decodes to one sheet, named, without rows or edits.
expect decode([]) == { sheets: [{ name: "Data", rows: [] }], edit: { sheet: 0, ops: [] } }

# ── Decoding bytes into a scenario. ──────────────────────────────────────

Reader : { bytes : List(U8), at : U64 }

next : Reader -> (Reader, U64)
next = |r| ({ ..r, at: r.at + 1 }, (r.bytes.get(r.at) ?? 0).to_u64())

pick : Reader, List(a), a -> (Reader, a)
pick = |r, options, fallback| {
	(rest, n) = next(r)
	(rest, options.get(n % options.len()) ?? fallback)
}

Scenario : { sheets : List(GenSheet), edit : EditPlan }

## Fragments that sheet names join, valid and not, DEL and a C1 control
## among them.
name_fragments : List(Str)
name_fragments = [
	"\u(7F)",
	"\u(85)",
	"Data",
	"data",
	"DATA",
	"Sheet1",
	"É",
	"é",
	"日本",
	"😀",
	"Q1 'x'",
	" ",
	"1",
	"History",
	"HISTORY",
	"history",
	"'",
	":",
	"\\",
	"/",
	"?",
	"*",
	"[",
	"]",
	"\u(1)",
	"\t",
	"\u(1F)",
	"abcdefghijklmnopqrstuvwxyz01234",
	Str.repeat("😀", 15),
	"",
]

## Valid names, most of the time, so that most workbooks are written and
## edited; a few repeat others without regard to ASCII case.
valid_names : List(Str)
valid_names = ["Data", "Sheet1", "Totals", "DATA", "É", "é", "日本", "Q1 'x'", "History1", "abcdefghijklmnopqrstuvwxyz01234", Str.repeat("😀", 15)]

text_pieces : List(Str)
text_pieces = [
	"a",
	"Z",
	" ",
	"\t",
	"\n",
	"\r",
	"\r\n",
	"\u(0)",
	"\u(1)",
	"\u(8)",
	"\u(B)",
	"\u(C)",
	"\u(1F)",
	"\u(7F)",
	"\u(85)",
	"_x0041_",
	"_x005F_",
	"_x005f_",
	"_xD800_",
	"_xDBFF__xDC00_",
	"_x000D_",
	"_x",
	"_x00",
	"_xABCD",
	"_X0041_",
	"x",
	"_",
	"0",
	"F",
	"&",
	"<",
	"]]>",
	"\"",
	"'",
	"\u(D7FF)",
	"\u(E000)",
	"\u(FFFD)",
	"\u(FFFE)",
	"\u(FFFF)",
	"\u(10000)",
	"\u(10FFFF)",
	"😀",
	"é",
	"日",
	"\u(2028)",
	"\u(FEFF)",
]

## Text of up to six pieces, a piece from the table or any scalar but a
## surrogate. Now and then, text at or one past the limit.
gen_text : Reader -> (Reader, Str)
gen_text = |reader| {
	(r0, count) = next(reader)
	if count == 255 {
		(r1, which) = next(r0)
		long = match which % 4 {
			0 => Str.repeat("😀", 16_383).concat("a")
			1 => Str.repeat("😀", 16_384)
			2 => Str.repeat("a", max_text)
			_ => Str.repeat("é", max_text + 1)
		}
		return (r1, long)
	}
	var $r = r0
	var $text = ""
	var $i = 0.U64
	while $i < count % 7 {
		(r1, kind) = next($r)
		if kind < 230 {
			$text = $text.concat(text_pieces.get(kind % text_pieces.len()) ?? "")
			$r = r1
		} else {
			(r2, a) = next(r1)
			(r3, b) = next(r2)
			(r4, c) = next(r3)
			raw = ((a * 65_536 + b * 256 + c) % 0x110000).to_u32_wrap()
			cp = if (raw >= 0xD800 and raw <= 0xDFFF) raw + 0x800 else raw
			$text = $text.concat(Str.from_utf8_lossy(utf8(cp)))
			$r = r4
		}
		$i = $i + 1
	}
	($r, $text)
}

decimal_values : List(Dec)
decimal_values = [0, 1, -1, 0.1, -0.5, 123456789.123456789, Dec.highest, Dec.lowest, Dec.from_attos(1), Dec.from_attos(-1), 100000000000000000000]

double_values : List(F64)
double_values = [0.0, -0.0, 5e-324, 2.2250738585072014e-308, F64.highest, F64.lowest, 1e21, 1e-7, 0.1, 9007199254740992.0, -1.5, F64.pi, F64.nan, F64.infinity, F64.infinity.negate()]

## Up to eight bytes, most significant first.
gen_bits : Reader, U64 -> (Reader, U64)
gen_bits = |reader, count| {
	var $r = reader
	var $bits = 0.U64
	var $i = 0.U64
	while $i < count {
		(r1, b) = next($r)
		$bits = $bits.shl_wrap(8).bitwise_or(b)
		$r = r1
		$i = $i + 1
	}
	($r, $bits)
}

## Error codes, among them `Other` codes that cannot read back as written:
## empty, padded, or spelling a code another tag names.
error_values : List(Xlsx.CellError)
error_values = [Null, DivZero, BadValue, BadRef, BadName, BadNum, NotAvailable, Other("#SPILL!"), Other("#CALC!"), Other("#GETTING_DATA"), Other("#FIELD!"), Other("#BLOCKED!"), Other("#CONNECT!"), Other("#BUSY!"), Other("#UNKNOWN!"), Other("#PYTHON!"), Other("#BAD\u(7)\r"), Other(""), Other(" #X "), Other("#N/A"), Other("#DIV/0!")]

## The codes the other error tags name, as Excel spells them.
classic_codes : List(Str)
classic_codes = ["#NULL!", "#DIV/0!", "#VALUE!", "#REF!", "#NAME?", "#NUM!", "#N/A"]

is_xml_space : U8 -> Bool
is_xml_space = |byte| byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r'

## An `Other` code reads back as itself when it is non-empty, starts and
## ends with no XML whitespace, and is not a code another tag names.
is_writable_code : Str -> Bool
is_writable_code = |code| {
	bytes = code.to_utf8()
	match (bytes.first(), bytes.last()) {
		(Ok(first), Ok(last)) => !is_xml_space(first) and !is_xml_space(last) and !classic_codes.contains(code)
		_ => Bool.False
	}
}

## Named moments: the first serials, Excel's leap day, and the last
## millisecond.
named_parts : List(Parts)
named_parts = [
	{ year: 1900, month: 1, day: 0, hour: 0, minute: 0, second: 0, millisecond: 0 },
	{ year: 1900, month: 1, day: 0, hour: 12, minute: 0, second: 0, millisecond: 0 },
	{ year: 1900, month: 1, day: 1, hour: 0, minute: 0, second: 0, millisecond: 0 },
	{ year: 1900, month: 2, day: 28, hour: 23, minute: 59, second: 59, millisecond: 999 },
	{ year: 1900, month: 2, day: 29, hour: 0, minute: 0, second: 0, millisecond: 0 },
	{ year: 1900, month: 2, day: 29, hour: 6, minute: 0, second: 0, millisecond: 1 },
	{ year: 1900, month: 3, day: 1, hour: 0, minute: 0, second: 0, millisecond: 0 },
	{ year: 9999, month: 12, day: 31, hour: 23, minute: 59, second: 59, millisecond: 999 },
	{ year: 9999, month: 12, day: 31, hour: 0, minute: 0, second: 0, millisecond: 0 },
	{ year: 1899, month: 12, day: 31, hour: 0, minute: 0, second: 0, millisecond: 0 },
	{ year: 10000, month: 1, day: 1, hour: 0, minute: 0, second: 0, millisecond: 0 },
	{ year: 1901, month: 2, day: 29, hour: 0, minute: 0, second: 0, millisecond: 0 },
	{ year: 2000, month: 2, day: 29, hour: 0, minute: 0, second: 0, millisecond: 0 },
]

gen_parts : Reader -> (Reader, Parts)
gen_parts = |reader| {
	(r0, kind) = next(reader)
	if kind % 3 == 0 {
		return pick(r0, named_parts, { year: 1900, month: 1, day: 1, hour: 0, minute: 0, second: 0, millisecond: 0 })
	}
	(r1, y) = gen_bits(r0, 2)
	(r2, month) = pick(r1, [1, 2, 3, 4, 6, 9, 11, 12, 0, 13], 1)
	(r3, d) = next(r2)
	(r4, time) = next(r3)
	(r5, hour) = pick(r4, [0, 1, 12, 23, 24], 0)
	(r6, minute) = pick(r5, [0, 30, 59, 60], 0)
	(r7, second) = pick(r6, [0, 1, 59, 60], 0)
	(r8, millisecond) = pick(r7, [0, 1, 500, 999, 1000], 0)
	year = (1899 + y % 8102).to_u16_wrap()
	day = (if (d >= 224) d % 33 else 1 + d % 31).to_u8_wrap()
	if time % 2 == 0 {
		(r8, { year, month, day, hour: 0, minute: 0, second: 0, millisecond: 0 })
	} else {
		(r8, { year, month, day, hour, minute, second, millisecond })
	}
}

## An ISO 8601 date, date and time, or date and time with a fraction and
## zone, with the fields' validity known, and now and then a defect that
## makes any of them malformed.
gen_iso : Reader -> (Reader, { text : Str, valid : Bool })
gen_iso = |reader| {
	(r0, y) = gen_bits(reader, 2)
	(r1, month) = pick(r0, [1, 2, 4, 12, 0, 13], 1)
	(r2, day) = pick(r1, [1, 28, 29, 30, 31, 0, 32], 1)
	(r3, form) = next(r2)
	(r4, hour) = pick(r3, [0, 9, 23, 25], 0)
	(r5, minute) = pick(r4, [0, 45, 59, 60], 0)
	(r6, second) = pick(r5, [0, 30, 59, 75], 0)
	(r7, fraction) = pick(r6, ["5", "123", "999999999"], "5")
	(r8, zone) = next(r7)
	(r9, offset_hour) = pick(r8, [0, 5, 14, 23, 24], 0)
	(r10, offset_minute) = pick(r9, [0, 30, 59, 60], 0)
	(r11, defect) = next(r10)
	year = y % 10_000
	date = "${pad(year, 4)}-${pad(month, 2)}-${pad(day, 2)}"
	date_ok = month >= 1 and month <= 12 and day >= 1 and day <= month_days(year.to_u16_wrap(), month.to_u8_wrap()).to_u64()
	time = match form % 4 {
		0 => { text: "", ok: Bool.True, kind: NoTime }
		1 => { text: "T${pad(hour, 2)}:${pad(minute, 2)}", ok: hour < 24 and minute < 60, kind: Minutes }
		2 => { text: "T${pad(hour, 2)}:${pad(minute, 2)}:${pad(second, 2)}", ok: hour < 24 and minute < 60 and second < 60, kind: Seconds }
		_ => { text: "T${pad(hour, 2)}:${pad(minute, 2)}:${pad(second, 2)}.${fraction}", ok: hour < 24 and minute < 60 and second < 60, kind: Fraction }
	}
	sign = if (zone % 2 == 0) "+" else "-"
	suffix = if time.kind == NoTime {
		{ text: "", ok: Bool.True }
	} else {
		match zone % 3 {
			0 => { text: "", ok: Bool.True }
			1 => { text: "Z", ok: Bool.True }
			_ => { text: "${sign}${pad(offset_hour, 2)}:${pad(offset_minute, 2)}", ok: offset_hour < 24 and offset_minute < 60 }
		}
	}
	well_formed = "${date}${time.text}${suffix.text}"
	valid = date_ok and time.ok and suffix.ok
	# Each defect makes the text malformed whatever its fields.
	text = match (defect % 16, time.kind) {
		(0, NoTime) => "${well_formed}x"
		(0, _) => "${date}t${time.text.drop_prefix("T")}${suffix.text}"
		(1, NoTime) => " ${well_formed}"
		(1, _) => "${date} ${time.text.drop_prefix("T")}${suffix.text}"
		(2, Seconds) => "${date}${time.text}.${suffix.text}"
		(2, Minutes) => "${date}${time.text}.5${suffix.text}"
		(2, _) => "${well_formed}Z"
		(3, NoTime) => "${pad(year, 5)}-${pad(month, 2)}-${pad(day, 2)}"
		(3, _) => "${date}${time.text}+${pad(offset_hour, 2)}${pad(offset_minute, 2)}"
		(4, NoTime) => "${date}T"
		(4, _) => "${date}${time.text}z"
		_ => well_formed
	}
	(r11, { text, valid: valid and text == well_formed })
}

gen_value : Reader -> (Reader, Gen)
gen_value = |reader| {
	(r0, kind) = next(reader)
	match kind % 12 {
		0 | 1 => (r0, Blank)
		2 | 3 => {
			(r1, text) = gen_text(r0)
			(r1, Text(text))
		}
		4 => {
			(r1, which) = next(r0)
			if which % 2 == 0 {
				(r2, dec) = pick(r1, decimal_values, 0)
				(r2, Decimal(dec))
			} else {
				(r2, bits) = gen_bits(r1, 8)
				(r2, Decimal(Dec.from_attos(bits.to_i64_wrap().to_i128().shl_wrap((bits % 64).to_u8_wrap()))))
			}
		}
		5 => {
			(r1, which) = next(r0)
			if which % 2 == 0 {
				(r2, double) = pick(r1, double_values, 0)
				(r2, Double(double))
			} else {
				(r2, bits) = gen_bits(r1, 8)
				(r2, Double(F64.from_bits(bits)))
			}
		}
		6 => {
			(r1, b) = next(r0)
			(r1, Boolean(b % 2 == 0))
		}
		7 => {
			(r1, error) = pick(r0, error_values, Null)
			(r1, Error(error))
		}
		8 | 9 => {
			(r1, parts) = gen_parts(r0)
			(r1, Date(parts))
		}
		_ => {
			(r1, iso) = gen_iso(r0)
			(r1, IsoDate(iso))
		}
	}
}

## A sheet name of up to two fragments.
gen_name : Reader -> (Reader, Str)
gen_name = |reader| {
	(r, kind) = next(reader)
	if kind < 160 {
		return pick(r, valid_names, "Data")
	}
	(r0, first) = pick(r, name_fragments, "")
	(r1, more) = next(r0)
	if more % 3 == 0 {
		(r2, second) = pick(r1, name_fragments, "")
		(r2, first.concat(second))
	} else {
		(r1, first)
	}
}

## Up to six rows of up to six values, and now and then a row that reaches
## the last column or one past it, or a sheet whose one row is the last or
## one past it.
gen_sheet : Reader -> (Reader, GenSheet)
gen_sheet = |reader| {
	(r0, name) = gen_name(reader)
	(r1, shape) = next(r0)
	if shape == 255 {
		(r2, which) = next(r1)
		(r3, value) = gen_value(r2)
		# A million rows take a while to write, so only two values of the
		# byte make them.
		rows = match which {
			2 => List.repeat([], max_row - 1).append([value])
			3 => List.repeat([], max_row).append([value])
			_ if which % 2 == 0 => [List.repeat(Blank, max_column - 1).append(value)]
			_ => [List.repeat(Blank, max_column).append(value)]
		}
		return (r3, { name, rows })
	}
	var $r = r1
	var $rows = []
	var $i = 0.U64
	while $i < shape % 7 {
		(r2, width) = next($r)
		$r = r2
		var $values = []
		var $j = 0.U64
		while $j < width % 7 {
			(r3, value) = gen_value($r)
			$values = $values.append(value)
			$r = r3
			$j = $j + 1
		}
		$rows = $rows.append($values)
		$i = $i + 1
	}
	($r, { name, rows: $rows })
}

## A cell reference, well-formed or not.
gen_cell : Reader -> (Reader, { text : Str, valid : Bool })
gen_cell = |reader| {
	(r0, kind) = next(reader)
	(r1, column) = pick(r0, [1, 2, 26, 27, 702, 703, 16_384], 1)
	(r2, row) = pick(r1, [1.U64, 2, 9, 10, 1_048_576], 1)
	if kind % 4 == 0 {
		(r3, bad) = pick(r2, ["", "A0", "XFE1", "A1048577", "a1", "$A$1", "1", "A", "A1B", " A1", "A1:B2"], "")
		(r3, { text: bad, valid: Bool.False })
	} else {
		(r2, { text: "${letters(column)}${row.to_str()}", valid: Bool.True })
	}
}

## A cell or a range of two cells, either way round, or a malformed range.
gen_range : Reader -> (Reader, { text : Str, valid : Bool })
gen_range = |reader| {
	(r0, kind) = next(reader)
	(r1, a) = gen_cell(r0)
	(r2, b) = gen_cell(r1)
	match kind % 5 {
		0 => (r2, a)
		1 | 2 => (r2, { text: "${a.text}:${b.text}", valid: a.valid and b.valid })
		3 => (r2, { text: "${a.text}:", valid: Bool.False })
		_ => (r2, { text: "${a.text}:${b.text}:${a.text}", valid: Bool.False })
	}
}

## Formula texts, with characters the writer escapes as `_xHHHH_`.
formula_texts : List(Str)
formula_texts = ["1+1", "SUM(A1:B2)", "", "A1&\"<x>\"", " A1 ", "'Sheet 1'!A1", "\"]]>\"", "\"é😀\"", "A1\n+1", "\tA1", "\"a\u(1)b\"", "\"x\r\ny\"", "\"_x0041_\"", "\"_x005F_x0041_\""]

gen_formula : Reader -> (Reader, GenFormula)
gen_formula = |reader| {
	(r0, kind) = next(reader)
	(r1, text) = pick(r0, formula_texts, "")
	(r2, range) = gen_range(r1)
	(r3, a) = gen_cell(r2)
	(r4, b) = gen_cell(r3)
	(r5, group) = pick(r4, [0, 1, 7, 4_294_967_295], 0)
	formula = match kind % 9 {
		0 => { formula: Constant, valid: Bool.True }
		1 => { formula: Formula(text), valid: Bool.True }
		2 => { formula: SharedFormula({ group, role: Source({ text, range: range.text }) }), valid: range.valid }
		3 => { formula: SharedFormula({ group, role: Member }), valid: Bool.True }
		4 => { formula: ArrayFormula({ text, range: range.text }), valid: range.valid }
		5 => { formula: DataTableFormula({ range: range.text, input: Row(Cell(a.text)) }), valid: range.valid and a.valid }
		6 => { formula: DataTableFormula({ range: range.text, input: Column(Deleted(a.text)) }), valid: range.valid and a.valid }
		_ => { formula: DataTableFormula({ range: range.text, input: RowAndColumn({ row: Cell(a.text), column: Deleted(b.text) }) }), valid: range.valid and a.valid and b.valid }
	}
	(r5, formula)
}

gen_place : Reader, U32 -> (Reader, Place)
gen_place = |reader, last| {
	(r0, kind) = next(reader)
	(r1, n) = next(r0)
	match kind % 4 {
		0 | 1 => (r1, After((1 + n % 3).to_u32_wrap()))
		2 => (r1, Existing(n))
		_ => pick(r1, [Exactly(0), Exactly(1), Exactly(27), Exactly(703), Exactly(last), Exactly(last + 1)], Exactly(1))
	}
}

gen_style : Reader -> (Reader, StylePick)
gen_style = |reader| {
	(r0, n) = next(reader)
	(r0, if (n % 8 == 7) Foreign else Pool(n))
}

gen_op : Reader -> (Reader, Op)
gen_op = |reader| {
	(r0, kind) = next(reader)
	(r1, row) = next(r0)
	(r2, cell) = next(r1)
	match kind % 8 {
		0 => (r2, DeleteCell({ row, cell }))
		1 => {
			(r3, column) = gen_place(r2, max_column.to_u32_wrap())
			(r4, value) = gen_value(r3)
			(r5, formula) = gen_formula(r4)
			(r6, style) = gen_style(r5)
			(r6, InsertCell({ row, column, value, formula, style, appended: cell % 8 == 0 }))
		}
		2 => (r2, DeleteRow(row))
		3 => {
			(r3, number) = gen_place(r2, max_row.to_u32_wrap())
			(r3, InsertRow({ number, appended: cell % 8 == 0 }))
		}
		4 => {
			(r3, value) = gen_value(r2)
			(r3, SetValue({ row, cell, value }))
		}
		5 => {
			(r3, formula) = gen_formula(r2)
			(r3, SetFormula({ row, cell, formula }))
		}
		6 => {
			(r3, style) = gen_style(r2)
			(r3, SetStyle({ row, cell, style }))
		}
		_ => {
			(r3, number) = gen_place(r2, max_row.to_u32_wrap())
			(r3, Renumber({ row, number }))
		}
	}
}

## Up to three sheets, the first byte choosing how many (none now and
## then), and an edit of up to eight operations.
decode : List(U8) -> Scenario
decode = |bytes| {
	(r0, count) = next({ bytes, at: 0 })
	var $r = r0
	var $sheets = []
	var $i = 0.U64
	while $i < (if (count == 255) 0 else 1 + count % 3) {
		(r1, sheet) = gen_sheet($r)
		$sheets = $sheets.append(sheet)
		$r = r1
		$i = $i + 1
	}
	# The edit reads the bytes from the end, so that the sheets and the edit
	# each keep their bytes as the other grows.
	(r2, index) = next({ bytes: bytes.rev(), at: 0 })
	(r3, op_count) = next(r2)
	$r = r3
	var $ops = []
	var $j = 0.U64
	while $j < op_count % 9 {
		(r4, op) = gen_op($r)
		$ops = $ops.append(op)
		$r = r4
		$j = $j + 1
	}
	{ sheets: $sheets, edit: { sheet: index, ops: $ops } }
}

# ── Inputs and declared examples. ────────────────────────────────────────

## Decoded bytes, or a declared scenario by name.
Input : [Generated(List(U8)), Declared(Str)]

generator : Fuzz.Generator(Input)
generator = Fuzz.map(Fuzz.bytes, |bytes| Generated(bytes))

scenario_of : Input -> Scenario
scenario_of = |input|
	match input {
		Generated(bytes) => decode(bytes)
		Declared(name) => declared_scenario(name)
	}

## The declared examples: the three whose allocations have exact ceilings,
## and one for every goal, so that each run reaches them all.
declared_names : List(Str)
declared_names = [
	"small-sheet",
	"large-sheet",
	"edit",
	"no-sheets",
	"empty-name",
	"long-name",
	"forbidden-character",
	"edge-apostrophe",
	"reserved-name",
	"repeated-name",
	"row-past-the-last",
	"column-past-the-last",
	"long-text",
	"malformed-iso-date",
	"padded-error-code",
	"edit-row-zero",
	"edit-row-repeated",
	"edit-column-past-the-last",
	"edit-column-repeated",
	"edit-foreign-style",
	"edit-long-text",
	"edit-malformed-iso-date",
	"edit-malformed-range",
	"edit-classic-error-code",
	"edit-many-merges",
]

declared_scenario : Str -> Scenario
declared_scenario = |name| {
	small = |sheet| [{ name: sheet, rows: small_rows }]
	unedited = |sheets| { sheets, edit: { sheet: 0, ops: [] } }
	edited = |op| { sheets: small("Small"), edit: { sheet: 0, ops: [op] } }
	malformed = |text| IsoDate({ text, valid: Bool.False })
	constant = { formula: Constant, valid: Bool.True }
	match name {
		"small-sheet" => unedited(small("Small"))
		"large-sheet" => unedited([{ name: "Large", rows: large_rows }])
		"edit" => { sheets: small("Small").append({ name: "Other", rows: [[Text("kept")]] }), edit: { sheet: 0, ops: declared_edit } }
		"no-sheets" => unedited([])
		"empty-name" => unedited(small(""))
		"long-name" => unedited(small(Str.repeat("😀", 16)))
		"forbidden-character" => unedited(small("Q1/Q2"))
		"edge-apostrophe" => unedited(small("'Q1'"))
		"reserved-name" => unedited(small("HISTORY"))
		"repeated-name" => unedited(small("Data").concat(small("DATA")))
		"row-past-the-last" => unedited([{ name: "Tall", rows: List.repeat([], max_row).append([Boolean(Bool.True)]) }])
		"column-past-the-last" => unedited([{ name: "Wide", rows: [List.repeat(Blank, max_column).append(Boolean(Bool.True))] }])
		"long-text" => unedited([{ name: "Long", rows: [[Text(Str.repeat("a", max_text + 1))]] }])
		"malformed-iso-date" => unedited([{ name: "Dates", rows: [[IsoDate({ text: "2025-02-03", valid: Bool.True }), malformed("2025-02-29")]] }])
		"padded-error-code" => unedited([{ name: "Errors", rows: [[Error(Other("#SPILL!")), Error(Other(" #X "))]] }])
		"edit-row-zero" => edited(InsertRow({ number: Exactly(0), appended: Bool.False }))
		"edit-row-repeated" => edited(InsertRow({ number: Existing(1), appended: Bool.False }))
		"edit-column-past-the-last" => edited(InsertCell({ row: 0, column: Exactly(16_385), value: Blank, formula: constant, style: Pool(0), appended: Bool.False }))
		"edit-column-repeated" => edited(InsertCell({ row: 1, column: Existing(2), value: Boolean(Bool.False), formula: constant, style: Pool(0), appended: Bool.False }))
		"edit-foreign-style" => edited(SetStyle({ row: 1, cell: 0, style: Foreign }))
		"edit-long-text" => edited(SetValue({ row: 0, cell: 2, value: Text(Str.repeat("😀", 16_384)) }))
		"edit-malformed-iso-date" => edited(SetValue({ row: 0, cell: 2, value: malformed("2025-02-03T12:45.5") }))
		"edit-malformed-range" => edited(SetFormula({ row: 1, cell: 1, formula: { formula: ArrayFormula({ text: "1", range: "A1:B0" }), valid: Bool.False } }))
		"edit-classic-error-code" => edited(SetValue({ row: 0, cell: 2, value: Error(Other("#N/A")) }))
		# Mutation renames declared examples; such a name is decoded as bytes.
		_ => decode(name.to_utf8())
	}
}

## Two rows of three values: a header and a record.
small_rows : List(List(Gen))
small_rows = [
	[Text("Name"), Text("Score"), Text("When")],
	[Text("Alice"), Decimal(95.5), Date({ year: 2025, month: 2, day: 3, hour: 12, minute: 45, second: 0, millisecond: 0 })],
]

## Sixteen times as many rows, with a value of every kind in each, all
## within the limits.
large_rows : List(List(Gen))
large_rows =
	List.repeat(0, 32)
		.map_with_index(
			|_, index| {
				n = index.to_u8_wrap()
				[
					Text("row ${index.to_str()} _x0041_\r\n"),
					Decimal(index.to_dec() / 8),
					Double(index.to_f64() * 1.5e10),
					Boolean(index % 2 == 0),
					Error(NotAvailable),
					Date({ year: 2000 + index.to_u16_wrap(), month: 1 + n % 12, day: 1 + n % 28, hour: n % 24, minute: 0, second: 0, millisecond: 0 }),
					IsoDate({ text: "2025-02-03T12:45:00Z", valid: Bool.True }),
					Blank,
				]
			},
		)

## An edit of the small sheet: a row inserted, a value changed, a formula
## of each kind set, a cell restyled with a date format and one deleted.
declared_edit : List(Op)
declared_edit = [
	InsertRow({ number: After(2), appended: Bool.False }),
	InsertCell({ row: 2, column: After(1), value: Text("new"), formula: { formula: ArrayFormula({ text: "A1:A2*2", range: "D4:E5" }), valid: Bool.True }, style: Pool(0), appended: Bool.False }),
	SetValue({ row: 1, cell: 1, value: Decimal(42) }),
	SetFormula({ row: 1, cell: 0, formula: { formula: SharedFormula({ group: 0, role: Source({ text: "B2*2", range: "A2:A9" }) }), valid: Bool.True } }),
	SetFormula({ row: 0, cell: 2, formula: { formula: DataTableFormula({ range: "C1:C4", input: RowAndColumn({ row: Cell("A1"), column: Cell("B1") }) }), valid: Bool.True } }),
	SetStyle({ row: 0, cell: 0, style: Pool(2) }),
	DeleteCell({ row: 0, cell: 1 }),
]

# ── Allocation ceilings. ─────────────────────────────────────────────────

allocations : Fuzz.Stats -> U64
allocations = |stats| stats.allocs + stats.reallocs

## Sheets, rows, values (blank or not) and the UTF-8 bytes of the text.
Size : { sheets : U64, rows : U64, positions : U64, text : U64 }

sheet_size : List(GenSheet) -> Size
sheet_size = |sheets|
	sheets.fold(
		{ sheets: 0, rows: 0, positions: 0, text: 0 },
		|size, sheet|
			sheet.rows.fold(
				{ ..size, sheets: size.sheets + 1 },
				|s, values| values.fold({ ..s, rows: s.rows + 1 }, |t, gen| { ..t, positions: t.positions + 1, text: t.text + gen_text_bytes(gen) }),
			),
	)

gen_text_bytes : Gen -> U64
gen_text_bytes = |gen|
	match gen {
		Text(text) => text.count_utf8_bytes()
		IsoDate({ text, .. }) => text.count_utf8_bytes()
		_ => 0
	}

## Exact ceilings for the declared examples: allocations and reallocations
## measured with Roc 0.1.0-RC2, roc-zip 0.3.0-rc5 and roc-fuzz 0.8.0.
##
## - small-sheet, 2 rows of 3 values: 560. Most of it is fixed: the five
##   metadata parts rendered as XML trees and the deflate state of the
##   archive, about 500 for any one-sheet workbook.
## - large-sheet, 32 rows of 8 values, 256 written: 4,885, about 17 for
##   each written cell beyond the fixed cost, as each is rendered to a
##   node, its text escaped and its row's XML appended.
## - edit, the small sheet and a one-cell sheet: 675, the second sheet's
##   part, name and relationships adding about 115.
##
## Every other input gets a linear ceiling with about twice that slack: a
## fixed 1,024, 256 a sheet, 8 a row (rows without written cells allocate
## nothing, so the million-row sheets stay well under), 32 a value and one
## for every 16 bytes of text, which is escaped in one pass.
create_ceiling : Input, List(GenSheet) -> U64
create_ceiling = |input, sheets|
	match input {
		Declared("small-sheet") => 560
		Declared("large-sheet") => 4_885
		Declared("edit") => 675
		_ => {
			size = sheet_size(sheets)
			1_024 + 256 * size.sheets + 8 * size.rows + 32 * size.positions + size.text // 16
		}
	}

## The same for `with_rows`, which parses the worksheet it replaces, renders
## the new rows and rewrites the workbook part to ask for recalculation.
##
## - small-sheet, the 2 rows written back as read: 313, about 250 of them
##   fixed (reading the worksheet and workbook parts, and the archive's
##   table of parts).
## - large-sheet, 32 rows written back: 5,478, about 10 for each row and
##   cell of the old rows and the new together.
## - edit, 3 rows and 7 cells after the edit: 375.
##
## Every other input: a fixed 1,024 and 24 for each row and cell, before
## and after the edit; a refused edit stops at the check and allocates
## only its error.
edit_ceiling : Input, List(Xlsx.Row), List(MRow) -> U64
edit_ceiling = |input, before, after|
	match input {
		Declared("small-sheet") => 313
		Declared("large-sheet") => 5_478
		Declared("edit") => 375
		_ => 1_024 + 24 * (cell_count(before) + after.fold(0, |n, row| n + 1 + row.cells.len()))
	}

cell_count : List(Xlsx.Row) -> U64
cell_count = |rows| rows.fold(0, |n, row| n + 1 + row.cells.len())

target = Fuzz.target_with!({
	name: "edit-roundtrip",
	examples: declared_names.map(|name| Fuzz.example({ name, revision: "1", make: || Declared(name) })),
	generator,
	test!,
	show: |input| Str.inspect(scenario_of(input)),
}).with_goals(goals)

## Every refusal of each entry point, and its success.
goals : List(Str)
goals = [
	"create refused no sheets",
	"create refused an empty name",
	"create refused a long name",
	"create refused a forbidden character",
	"create refused an edge apostrophe",
	"create refused a reserved name",
	"create refused a repeated name",
	"create refused a row",
	"create refused a column",
	"create refused long text",
	"create refused an ISO date",
	"create refused an error code",
	"create wrote a workbook",
	"with_rows refused a row number",
	"with_rows refused a row order",
	"with_rows refused a column",
	"with_rows refused a cell order",
	"with_rows refused a style",
	"with_rows refused long text",
	"with_rows refused an ISO date",
	"with_rows refused an error code",
	"with_rows refused a formula",
	"with_rows wrote the rows as read",
	"with_rows wrote edited rows",
	"with_rows kept its cost linear outside the rows",
]
