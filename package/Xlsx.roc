## Read, edit, save and create XLSX spreadsheets.
##
## ```roc
## workbook = Xlsx.open(bytes, {})?
## sheet = workbook.sheet("Orders")?
## for result in sheet.rows() {
## 	row = result?
## 	for cell in row.cells {
## 		# cell.column, cell.value, cell.formula, cell.style
## 	}
## }
##
## edited = sheet.with_rows(sheet.read_rows()?.drop_first(1))?
## saved = edited.to_bytes()
##
## created = Xlsx.create([{ name: "Scores", rows: [[Text("Alice"), Number(95)]] }])?
## ```
##
## Rows and columns are one-based, and only rows and cells present in the
## file are read, so gaps stay sparse. Saving copies every part of the
## original package an edit did not change, including the styles, charts
## and other workbook data outside the row model.
import parser.Parser
import parser.Xml
import xml.Document
import xml.Element
import xml.Node
import Archive
import Coordinate

Xlsx :: [].{

	## A row explicitly present in the worksheet. Its number is one-based.
	Row : { number : U32, cells : List(Cell) }

	## A cell explicitly present in a row. Its column is one-based; see
	## [Xlsx.cell_reference] for its A1 name.
	Cell : { column : U32, value : Value, formula : Formula, style : Style }

	## A cell's value. A formula cell's value is its stored result, when the
	## file has one. Excel stores a date or time as a number, a serial, with
	## a date or time number format; such a cell is a `DateTime`. A cell typed
	## as a date (`t="d"`) holds an ISO 8601 string instead.
	Value : [Blank, Text(Str), Number(Number), DateTime(DateTime), Boolean(Bool), Error(CellError), IsoDate(Str)]

	## A number as the file spells it, read once when the cell is. Excel
	## stores every number as a double, so [Number.to_f64] is always exact;
	## [Number.to_dec] gives the decimal the spelling denotes, so `0.1` is
	## exactly one tenth.
	Number :: Str.{

		## The double the cell holds.
		to_f64 : Number -> F64
		to_f64 = |Number.(text)| F64.from_str(text) ?? 0

		## The decimal the spelling denotes. Fails when that is beyond
		## [Dec]'s range or has more than 18 decimal places, as tiny doubles
		## spelled out do.
		to_dec : Number -> Try(Dec, [Unrepresentable])
		to_dec = |Number.(text)| Dec.from_str(text).map_err(|_| Unrepresentable)

		## The number as the file spells it, with surrounding XML whitespace
		## removed: `1`, `0.1`, `-6.25E+3`.
		to_str : Number -> Str
		to_str = |Number.(text)| text

		## Numbers are equal when they denote the same double, however
		## spelled.
		is_eq : Number, Number -> Bool
		is_eq = |a, b| a.to_f64() == b.to_f64()

		## A number for a cell. A cell holds a finite double.
		from_f64 : F64 -> Try(Number, [NotFinite])
		from_f64 = |value| if (value.is_finite()) Ok(Number.(value.to_str())) else Err(NotFinite)

		## A number for a cell, spelled as the decimal it is. The cell holds
		## the nearest double.
		from_dec : Dec -> Number
		from_dec = |value| Number.(value.to_str())

		## Parse a number as a worksheet spells one: an `xsd:double` such as
		## `-6.25E+3`, finite.
		from_str : Str -> Try(Number, [InvalidNumber])
		from_str = |text| if (is_double(text)) Ok(Number.(text)) else Err(InvalidNumber)

		## Number literals, as in `Number(95)` or `Number(0.1)`.
		from_numeral : Numeral -> Try(Number, [InvalidNumeral(Str)])
		from_numeral = |numeral| Dec.from_numeral(numeral).map_ok(Number.from_dec)
	}

	## A date and time as Excel stores it: a serial number of days since
	## the workbook's epoch, with the time of day as its fraction.
	##
	## In the 1900 date system, day 1 is 1900-01-01, and day 60 is
	## 1900-02-29, which never happened but which Excel and ECMA-376 keep for
	## compatibility; day 0 is shown as 1900-01-00. In the 1904 date system,
	## day 0 is 1904-01-01. Either system ends at 9999-12-31.
	DateTime :: { serial : Number, system : [Date1900, Date1904] }.{

		## The serial as the file stores it.
		serial : DateTime -> Number
		serial = |date_time| date_time.serial

		## The epoch the serial counts from, set for the whole workbook.
		system : DateTime -> [Date1900, Date1904]
		system = |date_time| date_time.system

		## The calendar date and time of day, to the nearest millisecond.
		## Fails for a serial before the epoch or after 9999-12-31.
		parts : DateTime -> Try(DateParts, [OutOfRange])
		parts = |date_time| serial_parts(date_time.serial.to_f64(), date_time.system)

		## The date and time in the 1900 date system, which new workbooks use.
		## Fails for a date outside 1900-01-00 to 9999-12-31, or a field out
		## of its range; 1900-02-29 is day 60.
		from_parts : DateParts -> Try(DateTime, [OutOfRange])
		from_parts = |calendar| {
			stamp = parts_serial(calendar)?
			Ok({ serial: stamp, system: Date1900 })
		}

		## Equal when they are the same instant: the same serial in the same
		## system, or serials 1,462 days apart in the 1904 and 1900 systems.
		is_eq : DateTime, DateTime -> Bool
		is_eq = |a, b| serial_1900(a) == serial_1900(b)
	}

	## A calendar date and time of day. Times default to midnight.
	DateParts := {
		year : U16,
		month : U8,
		day : U8,
		hour : U8 ?? 0,
		minute : U8 ?? 0,
		second : U8 ?? 0,
		millisecond : U16 ?? 0,
	}.{
		is_eq : DateParts, DateParts -> Bool
		is_eq = |a, b|
			a.year == b.year
				and a.month == b.month
				and a.day == b.day
				and a.hour == b.hour
				and a.minute == b.minute
				and a.second == b.second
				and a.millisecond == b.millisecond
	}

	## An error value in a cell: one of the seven ECMA-376 defines, or, as
	## read, `Other` with any other code as spelled, such as `#SPILL!`.
	## Excel stores its newer errors differently, and refuses such codes as
	## cell values, so the writer refuses `Other`.
	CellError : [Null, DivZero, BadValue, BadRef, BadName, BadNum, NotAvailable, Other(Str)]

	## What a cell stores to compute its value.
	##
	## - A shared formula is written once, in its group's `Source` cell with
	##   the range the group covers; every other cell of the group is a
	##   `Member` that Excel computes by shifting the source's references.
	## - An array formula's text is in the top-left cell of its range.
	## - A data table's cells take their inputs from one or two cells, an
	##   input whose cell was deleted keeping the reference it had.
	##
	## Calculation hints, `ca`, `aca` and `bx`, are not reported: they tell
	## Excel when to recalculate, and an edit has Excel recalculate
	## everything on load.
	Formula : [
		Constant,
		Formula(Str),
		SharedFormula({ group : U32, role : [Source({ text : Str, range : Str }), Member] }),
		ArrayFormula({ text : Str, range : Str }),
		DataTableFormula({ range : Str, input : [Row(InputCell), Column(InputCell), RowAndColumn({ row : InputCell, column : InputCell })] }),
	]

	## A data table's input cell, or one that was deleted (`del1`, `del2`).
	InputCell : [Cell(Str), Deleted(Str)]

	## A cell's formatting: an index into the stylesheet's cell formats,
	## `cellXfs`. Cells without one use the first, index 0.
	Style :: { xf : U32, format : NumberFormat }.{

		## The index of the cell's format in the stylesheet's `cellXfs`.
		xf_index : Style -> U32
		xf_index = |style| style.xf

		## How the cell's number is shown.
		number_format : Style -> NumberFormat
		number_format = |style| style.format

		## Styles are equal when they are the same cell format.
		is_eq : Style, Style -> Bool
		is_eq = |a, b| a.xf == b.xf
	}

	## A number format. `Code` is a format code such as `0.00` or
	## `yyyy-mm-dd`, either the workbook's own or one ECMA-376 assigns to a
	## built-in id. `Builtin` is a built-in id whose code depends on the
	## locale Excel runs in, such as 5, a currency.
	NumberFormat : [Code(Str), Builtin(U32)]

	## Limits checked when indexing or inflating workbook parts and reading XML.
	Limits := {
		max_entries : U64 ?? 65_536,
		max_metadata_bytes : U64 ?? 16_777_216,
		max_worksheet_bytes : U64 ?? 268_435_456,
		max_shared_strings_bytes : U64 ?? 134_217_728,
		max_xml_depth : U64 ?? 128,
		max_xml_attributes : U64 ?? 256,
		max_xml_elements : U64 ?? 33_554_432,
	}

	## Why a workbook cannot be opened. Parts are named as the archive
	## stores them.
	OpenError : [
		InvalidArchive(ArchiveProblem),
		LimitExceeded({ limit : Limit, max : U64, at : [Package, Part(Str)] }),
		DuplicatePart(Str),
		MissingPart(Str),
		InvalidPartTarget({ source : Str, target : Str }),
		InvalidXmlEncoding(Str),
		InvalidXml({ part : Str, line : U64, column : U64, problem : Str }),
		UnexpectedRoot({ part : Str, expected : Str }),
		MissingWorkbook,
		MissingRelationship({ part : Str, id : Str }),
		InvalidRelationship({ part : Str, problem : [MissingId, MissingType(Str), MissingTarget(Str)] }),
		DuplicateRelationship({ part : Str, id : Str }),
		DuplicateRelationshipType({ part : Str, kind : Str }),
		InvalidSheet({ part : Str, problem : [MissingName, DuplicateName(Str), MissingRelationshipId(Str), InvalidState({ name : Str, state : Str })] }),
		InvalidStylesheet({ part : Str, problem : [MissingNumberFormatId, InvalidNumberFormatId(Str), MissingFormatCode(U32)] }),
	]

	## Why a worksheet's rows cannot be read. A reference or row number is
	## as written, or the one an omitted reference would have had.
	RowsError : [
		InvalidArchive(ArchiveProblem),
		LimitExceeded({ limit : Limit, max : U64, at : [Package, Part(Str)] }),
		InvalidXmlEncoding(Str),
		InvalidXml({ part : Str, line : U64, column : U64, problem : Str }),
		UnexpectedRoot({ part : Str, expected : Str }),
		InvalidContainer({ part : Str, name : Str, reason : [Missing, Duplicate] }),
		UnsupportedWorksheetMarkup({ part : Str }),
		InvalidRow({ part : Str, number : Str, reason : [Number, Order] }),
		InvalidCell({ part : Str, reference : Str, reason : [Reference, Order, Style, Value, Type, SharedStringIndex, Formula] }),
	]

	## The limit in [Limits] that a part or the package exceeded.
	Limit : [MaxEntries, MaxMetadataBytes, MaxWorksheetBytes, MaxSharedStringsBytes, MaxXmlDepth, MaxXmlAttributes, MaxXmlElements]

	## Why the ZIP container cannot be read. Entry names are as stored.
	ArchiveProblem : [
		NotZip,
		Truncated,
		UndecodableEntryName,
		EmptyEntryName,
		EntryNameTooLong(Str),
		DuplicateEntry(Str),
		UnsupportedCompression(U16),
		CorruptData(Str),
		SizeMismatch(Str),
		ChecksumMismatch(Str),
	]

	## An opened workbook: its sheet list, shared strings, cell formats and
	## date system, with the original package for saving. Worksheet parts are
	## inflated only when their rows are read or replaced.
	Workbook :: {
		archive : Archive,
		worksheets : List(SheetEntry),
		sheet_index : SheetIndex,
		context : Context,
		limits : Limits,
		metadata : Metadata,
	}.{

		## The worksheets, in workbook order. Chartsheets, dialog sheets and
		## macro sheets are not listed. A sheet with an empty relationship id,
		## which Excel writes for a macro module sheet and opens as an empty
		## worksheet, is listed with no rows.
		sheets : Workbook -> List(Sheet)
		sheets = |workbook| workbook.worksheets.map_with_index(|entry, index| { workbook, index, entry })

		## The worksheet with this name. Names are compared as Excel compares
		## them, without regard to case; ASCII letters are folded.
		sheet : Workbook, Str -> Try(Sheet, [SheetNotFound(Str)])
		sheet = |workbook, name| {
			index = match workbook.sheet_index {
				Linear => workbook.worksheets.find_first_index(|entry| entry.name.caseless_ascii_equals(name)) ? |_| SheetNotFound(name)
				Indexed(names) => Box.unbox(names).get(Archive.ascii_lowercase(name)) ? |_| SheetNotFound(name)
			}
			entry = workbook.worksheets.get(index) ? |_| SheetNotFound(name)
			Ok({ workbook, index, entry })
		}

		## Save the workbook as XLSX bytes, with its parts in their original
		## order. A part no edit changed keeps its name and its compressed
		## payload; an edited part is compressed afresh. The ZIP headers and
		## directory are written anew. Opening checked that each entry can be
		## copied, so saving cannot fail.
		to_bytes : Workbook -> List(U8)
		to_bytes = |workbook| Archive.to_bytes(workbook.archive)

		## Save the workbook one ZIP entry at a time, then the directory.
		## Writing each chunk in order gives the bytes of [Workbook.to_bytes]
		## without holding the whole output in memory.
		chunks : Workbook -> Iter(List(U8))
		chunks = |workbook| Archive.chunks(workbook.archive)
	}

	## A worksheet of an opened [Workbook].
	Sheet :: { workbook : Workbook, index : U64, entry : SheetEntry }.{

		## The sheet's name as Excel shows it on its tab.
		name : Sheet -> Str
		name = |sheet| sheet.entry.name

		## Whether Excel shows the sheet's tab. A very hidden sheet can be
		## shown again only from VBA.
		visibility : Sheet -> [Visible, Hidden, VeryHidden]
		visibility = |sheet| sheet.entry.visibility

		## The rows explicitly present in the worksheet, in file order. The
		## worksheet is inflated when the first row is asked for, then its XML
		## is read one row at a time without building a sheet DOM, so a loop
		## that stops early, after a header say, reads no further. A failure
		## is the last item.
		##
		## ```roc
		## for result in sheet.rows() {
		## 	row = result?
		## 	# ...
		## }
		## ```
		##
		## Rows, cells and values inside markup-compatibility AlternateContent
		## are read from its Fallback, as ECMA-376 Part 3 directs a consumer
		## that understands none of its Choices' extensions; AlternateContent
		## around the grid itself is UnsupportedWorksheetMarkup. Strings may share the sheet's inflated buffer. Call
		## `Str.release_excess_capacity` on an individual string to keep it
		## without retaining that buffer.
		rows : Sheet -> Iter(Try(Row, RowsError))
		rows = |sheet| {
			archive = sheet.workbook.archive
			limits = sheet.workbook.limits
			context = sheet.workbook.context
			part = sheet.entry.part
			Iter.custom(
				Unopened,
				Err(Unknown),
				|state|
					match (state, part) {
						(Unopened, NoPart) => Err(NoMore)
						(Unopened, Part(worksheet)) =>
							match worksheet_walker(archive, limits, worksheet) {
								Ok(start) => next_row(context, start, 0)
								Err(failure) => Ok((Err(rows_error(failure)), Ended))
							}
						(Reading({ walker: current, previous }), _) => next_row(context, current, previous)
						(Ended, _) => Err(NoMore)
					},
			)
		}

		## Collect the worksheet's rows, stopping at the first failure.
		read_rows : Sheet -> Try(List(Row), RowsError)
		read_rows = |sheet| {
			workbook = sheet.workbook
			worksheet = match sheet.entry.part {
				Part(found) => found
				NoPart => return Ok([])
			}
			var $walker = worksheet_walker(workbook.archive, workbook.limits, worksheet) ? rows_error
			context = workbook.context
			var $previous = 0.U32
			var $rows = []
			# Collect with the same row step as rows(), without allocating a new iterator per row.
			while Bool.True {
				match next_row(context, $walker, $previous) {
					Ok((Ok(row), Reading({ walker: next, previous }))) => {
						$walker = next
						$previous = previous
						$rows = $rows.append(row)
					}
					Ok((Err(error), _)) => return Err(error)
					Ok((Ok(_), _)) => crash "roc-xlsx bug: a decoded row has no continuation"
					Err(NoMore) => return Ok($rows)
				}
			}
		}

		## The workbook with this worksheet's rows replaced, ready to save with
		## [Workbook.to_bytes]. Rows and the cells of each row are in
		## increasing order; a cell's style is one of the workbook's cell
		## formats, and its value one Excel can hold, as for [Xlsx.create].
		##
		## ```roc
		## rows = sheet.read_rows()?
		## edited = sheet.with_rows(rows.map(|row| { ..row, cells: row.cells.drop_first(1) }))?
		## ```
		##
		## The rest of the worksheet stays as it was: column widths, merged
		## cells, conditional formats and so on. A row keeps the attributes it
		## had, such as its height. Cells are written from their [Cell]
		## records, text as inline strings and dates in the workbook's date
		## system. A cell written back as it was read keeps its other
		## attributes, such as the `cm` metadata of a dynamic array formula or
		## the `vm` of a value with rich data; a changed cell does not, as they
		## described what it held before. Formula results elsewhere can be stale once cells change, so
		## the workbook asks Excel to recalculate when it opens, and its
		## calculation chain, which Excel rebuilds, is dropped. Every other
		## part is saved unchanged.
		with_rows : Sheet, List(Row) -> Try(Workbook, EditError)
		with_rows = |sheet, replacement| {
			workbook = sheet.workbook
			check_rows(sheet.entry.name, replacement, workbook.context.formats.len())?
			unreadable = |failure| Unreadable(rows_error(failure))
			worksheet = match sheet.entry.part {
				Part(found) => found
				NoPart => return Err(MissingWorksheet(sheet.entry.name))
			}
			part = read_part(workbook.archive, workbook.limits, worksheet, MaxWorksheetBytes) ? unreadable
			text = edited_worksheet(part, workbook.limits, workbook.context, replacement) ? unreadable
			edited = workbook.archive.replace(part.path, text)
			archive = recalculate(edited, workbook.limits, workbook.metadata) ? unreadable
			Ok({ ..workbook, archive })
		}
	}

	## Open a workbook: its sheet list, date system and shared strings.
	## Worksheets are read only when their rows are. Pass `{}` for the
	## default [Limits], or set the ones to change.
	##
	## ```roc
	## workbook = Xlsx.open(bytes, { max_worksheet_bytes: 64 * 1_048_576 })?
	## ```
	open : List(U8), Limits -> Try(Workbook, OpenError)
	open = |bytes, limits|
		match open_parts(bytes, limits) {
			Ok({ archive, worksheets, sheet_index, context, metadata }) => Ok({ archive, worksheets, sheet_index, context, limits, metadata })
			Err(failure) => Err(open_error(failure))
		}

	## The A1 name of a one-based row and column: row 7 of column 2 is `B7`.
	cell_reference : { row : U32, column : U32 } -> Str
	cell_reference = |coordinate| Coordinate.reference(coordinate)

	## Why a workbook cannot be created. Rows and columns are one-based.
	CreateError : [
		NoSheets,
		InvalidSheetName({ name : Str, problem : [Empty, TooLong, ForbiddenCharacter(Str), EdgeApostrophe, Reserved] }),
		DuplicateSheetName(Str),
		UnwritableRow({ sheet : Str, number : U64, reason : [Number] }),
		UnwritableCell({ sheet : Str, row : U64, column : U64, reason : [Column, TextTooLong, IsoDate, ErrorCode] }),
	]

	## Why rows cannot replace a worksheet's: a row or cell that the file
	## format or Excel would refuse, or a part the edit has to read that
	## cannot be read.
	EditError : [
		UnwritableRow({ sheet : Str, number : U64, reason : [Number, Order] }),
		UnwritableCell({ sheet : Str, row : U64, column : U64, reason : [Column, Order, Style, TextTooLong, IsoDate, ErrorCode, Formula] }),
		Unreadable(RowsError),
		MissingWorksheet(Str),
	]

	## Create a workbook. Each sheet's rows are lists of values, from
	## column A and row 1; a `Blank` value leaves its cell out.
	##
	## ```roc
	## bytes = Xlsx.create([{ name: "Scores", rows: [[Text("Name"), Text("Score")], [Text("Alice"), Number(95)]] }])?
	## ```
	##
	## Dates and times are written as serials in the 1900 date system with a
	## `yyyy-mm-dd` format, or `yyyy-mm-dd hh:mm:ss` when they have a time
	## of day; other cells use the default format.
	##
	## Sheet names follow Excel's rules: 1 to 31 characters, none of
	## `: \ / ? * [ ]` or a control character, no apostrophe at either end,
	## not `History`, and unique without regard to case. A sheet holds at
	## most 1,048,576 rows and 16,384 columns, and a cell at most 32,767
	## characters of text. An error is one of the seven ECMA-376 defines, so
	## `Error(Other(code))` is refused. An `IsoDate` is an ISO 8601 date, `2025-02-03`,
	## or date and time, `2025-02-03T12:45:00`, with an optional fraction of a
	## second and `Z` or offset.
	##
	## Text is written as given, whitespace and line endings included.
	## Characters XML cannot express (control characters other than tab and
	## newline, and U+FFFE and U+FFFF) are written as `_xHHHH_`, as Excel
	## writes and decodes them; other readers show the sequence literally.
	create : List({ name : Str, rows : List(List(Value)) }) -> Try(List(U8), CreateError)
	create = |sheets| {
		if sheets.is_empty() {
			return Err(NoSheets)
		}
		var $names = Set.with_capacity(sheets.len())
		for sheet in sheets {
			sheet_name_problem(sheet.name) ? |problem| InvalidSheetName({ name: sheet.name, problem })
			key = Archive.ascii_lowercase(sheet.name)
			previous_count = $names.len()
			$names = $names.insert(key)
			if $names.len() == previous_count {
				return Err(DuplicateSheetName(sheet.name))
			}
		}
		names = sheets.map(|sheet| sheet.name)
		worksheets = sheets.map_with_index(|sheet, index| { sheet, index }).iter().map(
			|{ sheet, index }| {
				content = created_worksheet(sheet.name, sheet.rows)?
				Ok({ path: "xl/worksheets/sheet${(index + 1).to_str()}.xml", content })
			},
		)
		# Keep the existing ZIP writer for one sheet. If the metadata renderer
		# will reject a name, report row errors before it tries that name.
		if sheets.len() == 1 or names.any(|name| name.contains("\u(FFFE)") or name.contains("\u(FFFF)")) {
			var $parts = List.with_capacity(sheets.len())
			for part in worksheets {
				$parts = $parts.append(part?)
			}
			return Ok(Archive.create(package_parts(names).concat($parts)))
		}
		metadata = package_parts(names)
		Archive.create_streamed(metadata.iter().map(|part| Ok(part)).concat(worksheets))
	}
}

# What reading a worksheet needs from the rest of the workbook.
Context : { strings : List(Str), formats : List(Format), system : [Date1900, Date1904] }

# A cell format of the stylesheet, reduced to its number format.
Format : { code : Xlsx.NumberFormat, is_date : Bool }

general_format : Format
general_format = { code: Code("General"), is_date: Bool.False }

# The number format of each of the stylesheet's cell formats, in order
# (ECMA-376 Part 1, 18.8.10 and 18.8.30). A workbook's own format codes
# replace built-in ones with the same id.
read_formats : Part, Xlsx.Limits -> Try(List(Format), Failure)
read_formats = |part, limits| {
	invalid = |problem| InvalidStylesheet({ part: part.path, problem })
	initial_codes : Dict(U32, [Unclassified(Str), Classified(Format)])
	initial_codes = Dict.empty()
	read = fold_walk(
		walker(part, limits, Spreadsheet, ["styleSheet", "numFmts", "numFmt"], AnyContainers)?,
		StyleFormats,
		{ ids: [], codes: initial_codes, invalid_id: Err(Missing) },
		|state, element| {
			if element.name.local == "numFmt" {
				raw_id = attribute(element.attributes, "numFmtId") ? |_| invalid(MissingNumberFormatId)
				id = xml_u32_index(raw_id) ? |_| invalid(InvalidNumberFormatId(raw_id))
				code = attribute(element.attributes, "formatCode") ? |_| invalid(MissingFormatCode(id))
				return Ok({ ..state, codes: state.codes.insert(id, Unclassified(decode_xstring(code))) })
			}
			# A custom-format or XML error takes precedence over a cell-format id error.
			match state.invalid_id {
				Ok(_) => return Ok(state)
				Err(_) => {}
			}
			raw = attribute(element.attributes, "numFmtId") ?? "0"
			match xml_u32_index(raw) {
				Ok(id) => Ok({ ..state, ids: state.ids.append(id) })
				Err(_) => Ok({ ..state, invalid_id: Ok(raw) })
			}
		},
	)?
	match read.invalid_id {
		Ok(raw) => return Err(invalid(InvalidNumberFormatId(raw)))
		Err(_) => {}
	}
	# Classify the final custom definition on its first use by a cell format.
	var $codes = read.codes
	var $formats = List.with_capacity(read.ids.len())
	for id in read.ids {
		format = match $codes.get(id) {
			Ok(Classified(existing)) => existing
			Ok(Unclassified(code)) => {
				classified = { code: Code(code), is_date: is_date_code(code) }
				$codes = $codes.insert(id, Classified(classified))
				classified
			}
			Err(_) => {
				code = match builtin_code(id) {
					Ok(known) => Code(known)
					Err(_) => Builtin(id)
				}
				{ code, is_date: is_date_builtin(id) }
			}
		}
		$formats = $formats.append(format)
	}
	Ok($formats)
}

## Style format definitions can follow their uses and keep error priority.
expect {
	read = |body| read_formats({ path: "styles.xml", text: "<styleSheet xmlns='${sheet_ns}'>${body}</styleSheet>" }, {})
	wrapped = "<mc:AlternateContent xmlns:mc='http://schemas.openxmlformats.org/markup-compatibility/2006'><mc:Choice xmlns:ext='urn:extension' Requires='ext'><xf numFmtId='0'/></mc:Choice><mc:Fallback><xf numFmtId='164'/></mc:Fallback></mc:AlternateContent>"
	ordered = "<cellXfs>${wrapped}<xf/></cellXfs><numFmts><numFmt numFmtId='164' formatCode='0'/><numFmt numFmtId='164' formatCode='yyyy-mm-dd'/></numFmts>"
	bad_xf = "<cellXfs><xf numFmtId='bad'/></cellXfs>"
	read(ordered) == Ok([{ code: Code("yyyy-mm-dd"), is_date: Bool.True }, general_format])
		and read(bad_xf) == Err(InvalidStylesheet({ part: "styles.xml", problem: InvalidNumberFormatId("bad") }))
		and read(bad_xf.concat("<numFmts><numFmt numFmtId='165'/></numFmts>")) == Err(InvalidStylesheet({ part: "styles.xml", problem: MissingFormatCode(165) }))
		and match read("<cellXfs><xf numFmtId='bad'><alignment></xf></cellXfs>") {
			Err(InvalidXml({ part: "styles.xml", .. })) => Bool.True
			_ => Bool.False
		}
		and match read(bad_xf.concat("<broken>")) {
			Err(InvalidXml(_)) => Bool.True
			_ => Bool.False
		}
}

# The format codes ECMA-376 assigns to built-in ids (Part 1, 18.8.30). The
# other ids below 164 depend on the locale.
builtin_code : U32 -> Try(Str, [LocaleDependent])
builtin_code = |id|
	match id {
		0 => Ok("General")
		1 => Ok("0")
		2 => Ok("0.00")
		3 => Ok("#,##0")
		4 => Ok("#,##0.00")
		9 => Ok("0%")
		10 => Ok("0.00%")
		11 => Ok("0.00E+00")
		12 => Ok("# ?/?")
		13 => Ok("# ??/??")
		14 => Ok("mm-dd-yy")
		15 => Ok("d-mmm-yy")
		16 => Ok("d-mmm")
		17 => Ok("mmm-yy")
		18 => Ok("h:mm AM/PM")
		19 => Ok("h:mm:ss AM/PM")
		20 => Ok("h:mm")
		21 => Ok("h:mm:ss")
		22 => Ok("m/d/yy h:mm")
		37 => Ok("#,##0 ;(#,##0)")
		38 => Ok("#,##0 ;[Red](#,##0)")
		39 => Ok("#,##0.00;(#,##0.00)")
		40 => Ok("#,##0.00;[Red](#,##0.00)")
		45 => Ok("mm:ss")
		46 => Ok("[h]:mm:ss")
		47 => Ok("mmss.0")
		48 => Ok("##0.0E+0")
		49 => Ok("@")
		_ => Err(LocaleDependent)
	}

# Built-in date and time formats, including the locale-dependent East
# Asian ones. 46 is an elapsed time, a duration rather than a date.
is_date_builtin : U32 -> Bool
is_date_builtin = |id| (id >= 14 and id <= 22) or (id >= 27 and id <= 36) or id == 45 or id == 47 or (id >= 50 and id <= 58)

# A format code shows a date or time when the section for positive numbers
# has a date or time token of ECMA-376 Part 1, 18.8.31: d, m, y, h, s,
# AM/PM or A/P. The era tokens of some locales (e, g, b) are extensions of
# Excel's, not the standard's, and are not date tokens here. Quoted text,
# escaped characters, the character after `_` or `*`, and bracketed tokens
# such as colours, conditions and locales are not tokens. An elapsed-time
# bracket such as [h] or [mm] makes the section a duration instead.
is_date_code : Str -> Bool
is_date_code = |code| {
	bytes = code.to_utf8()
	lower = |byte| if (byte >= 'A' and byte <= 'Z') byte + 32 else byte
	var $at = 0.U64
	var $quoted = Bool.False
	var $date = Bool.False
	while $at < bytes.len() {
		byte = bytes.get($at) ?? 0
		if $quoted {
			if byte == '"' {
				$quoted = Bool.False
			}
			$at = $at + 1
		} else if byte == '"' {
			$quoted = Bool.True
			$at = $at + 1
		} else if byte == '\\' or byte == '_' or byte == '*' {
			$at = $at + 2
		} else if byte == '[' {
			first = lower(bytes.get($at + 1) ?? 0)
			var $elapsed = first == 'h' or first == 'm' or first == 's'
			var $end = $at + 1
			while $end < bytes.len() {
				next = bytes.get($end) ?? 0
				if next == ']' {
					break
				}
				$elapsed = $elapsed and lower(next) == first
				$end = $end + 1
			}
			if $elapsed {
				return Bool.False
			}
			$at = $end + 1
		} else if byte == ';' {
			break
		} else {
			if !$date {
				$date = match lower(byte) {
					'd' | 'm' | 'y' | 'h' | 's' => Bool.True
					'a' => {
						second = lower(bytes.get($at + 1) ?? 0)
						third = lower(bytes.get($at + 2) ?? 0)
						if second == '/' {
							third == 'p'
						} else {
							second == 'm' and third == '/' and lower(bytes.get($at + 3) ?? 0) == 'p' and lower(bytes.get($at + 4) ?? 0) == 'm'
						}
					}
					_ => Bool.False
				}
			}
			$at = $at + 1
		}
	}
	$date
}

# ECMA-376 Part 1, 18.17.4. Days are counted with Excel's fictitious
# 1900-02-29 as day 60, and times rounded to the millisecond.
serial_parts : F64, [Date1900, Date1904] -> Try(Xlsx.DateParts, [OutOfRange])
serial_parts = |serial, system| {
	limit = match system {
		Date1900 => 2_958_466
		Date1904 => 2_957_004
	}
	if !(serial >= 0) or serial >= limit {
		return Err(OutOfRange)
	}
	whole = serial.floor_to_i64_try() ? |_| OutOfRange
	rounded = ((serial - whole.to_f64()) * 86_400_000 + 0.5).floor_to_i64_try() ? |_| OutOfRange
	{ days, millis } = if (rounded == 86_400_000) { days: whole + 1, millis: 0 } else { days: whole, millis: rounded }
	time = {
		hour: (millis // 3_600_000).to_u8_wrap(),
		minute: ((millis // 60_000) % 60).to_u8_wrap(),
		second: ((millis // 1000) % 60).to_u8_wrap(),
		millisecond: (millis % 1000).to_u16_wrap(),
	}
	date = match system {
		Date1900 =>
			if days == 0 {
				{ year: 1900, month: 1, day: 0 }
			} else if days == 60 {
				{ year: 1900, month: 2, day: 29 }
			} else if days < 60 {
				civil_from_days(days - 25_568)
			} else {
				civil_from_days(days - 25_569)
			}
		Date1904 => civil_from_days(days - 24_107)
	}
	if date.year > 9999 {
		return Err(OutOfRange)
	}
	Ok({ year: date.year, month: date.month, day: date.day, hour: time.hour, minute: time.minute, second: time.second, millisecond: time.millisecond })
}

# The 1900-system serial of a date and time, spelled exactly.
parts_serial : Xlsx.DateParts -> Try(Xlsx.Number, [OutOfRange])
parts_serial = |parts| {
	year = parts.year
	month = parts.month
	day = parts.day
	if parts.hour > 23 or parts.minute > 59 or parts.second > 59 or parts.millisecond > 999 {
		return Err(OutOfRange)
	}
	days =
		if year == 1900 and month == 1 and day == 0 {
			0
		} else if year == 1900 and month == 2 and day == 29 {
			60
		} else {
			if year < 1900 or year > 9999 or month < 1 or month > 12 or day < 1 or day > days_in_month(year, month) {
				return Err(OutOfRange)
			}
			since_epoch = days_from_civil(year, month, day)
			serial = since_epoch + 25_569
			if (serial < 61) serial - 1 else serial
		}
	millis = ((parts.hour.to_u64() * 60 + parts.minute.to_u64()) * 60 + parts.second.to_u64()) * 1000 + parts.millisecond.to_u64()
	if millis == 0 {
		Ok(Xlsx.Number.(days.to_str()))
	} else {
		Ok(Xlsx.Number.from_dec(days.to_dec() + millis.to_dec() / 86_400_000))
	}
}

# A serial in the 1900 system, to compare instants across systems.
serial_1900 : Xlsx.DateTime -> F64
serial_1900 = |date_time|
	match date_time.system() {
		Date1900 => date_time.serial().to_f64()
		Date1904 => date_time.serial().to_f64() + 1462
	}

days_in_month : U16, U8 -> U8
days_in_month = |year, month|
	match month {
		2 => if (year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)) 29 else 28
		4 | 6 | 9 | 11 => 30
		_ => 31
	}

# Proleptic Gregorian dates and days since 1970-01-01, after Howard
# Hinnant's chrono-compatible algorithms.
days_from_civil : U16, U8, U8 -> I64
days_from_civil = |year, month, day| {
	y = year.to_i64() - (if (month <= 2) 1 else 0)
	era = (if (y >= 0) y else y - 399) // 400
	year_of_era = y - era * 400
	m = month.to_i64()
	day_of_year = (153 * (if (m > 2) m - 3 else m + 9) + 2) // 5 + day.to_i64() - 1
	day_of_era = year_of_era * 365 + year_of_era // 4 - year_of_era // 100 + day_of_year
	era * 146_097 + day_of_era - 719_468
}

civil_from_days : I64 -> { year : U16, month : U8, day : U8 }
civil_from_days = |since_epoch| {
	z = since_epoch + 719_468
	era = (if (z >= 0) z else z - 146_096) // 146_097
	day_of_era = z - era * 146_097
	year_of_era = (day_of_era - day_of_era // 1460 + day_of_era // 36_524 - day_of_era // 146_096) // 365
	day_of_year = day_of_era - (365 * year_of_era + year_of_era // 4 - year_of_era // 100)
	mp = (5 * day_of_year + 2) // 153
	day = day_of_year - (153 * mp + 2) // 5 + 1
	month = if (mp < 10) mp + 3 else mp - 9
	year = year_of_era + era * 400 + (if (month <= 2) 1 else 0)
	{ year: year.to_u16_wrap(), month: month.to_u8_wrap(), day: day.to_u8_wrap() }
}

# A worksheet listed by the workbook, with the name of its part.
SheetEntry : { name : Str, part : [Part(Str), NoPart], visibility : [Visible, Hidden, VeryHidden] }

# A boxed table keeps the workbook small on the usual linear lookup path.
SheetIndex : [Linear, Indexed(Box(Dict(Str, U64)))]

Part : { path : Str, text : Str }

open_parts : List(U8), Xlsx.Limits -> Try({ archive : Archive, worksheets : List(SheetEntry), sheet_index : SheetIndex, context : Context, metadata : Metadata }, Failure)
open_parts = |bytes, limits| {
	source = Archive.open(bytes, limits.max_entries) ? |error| archive_failure(error, limits)
	root = read_part(source, limits, "_rels/.rels", MaxMetadataBytes)?
	root_relationships = read_relationships(root, limits)?
	workbook_rel = relation_by_type(root.path, root_relationships, "officeDocument")?
	workbook_source = match workbook_rel {
		Ok(rel) => resolve_target("", rel)?
		Err(_) => return Err(MissingWorkbook)
	}
	workbook_part = read_part(source, limits, workbook_source, MaxMetadataBytes)?
	workbook_rels = read_part(source, limits, relationship_part(workbook_part.path), MaxMetadataBytes)?
	relationships = read_relationships(workbook_rels, limits)?
	listed = fold_walk(
		walker(workbook_part, limits, Spreadsheet, ["workbook", "sheets", "sheet"], AnyContainers)?,
		WorkbookProperties,
		{ sheets: [], names: Set.empty(), system: Date1900 },
		|state, element| {
			if element.name.local == "workbookPr" {
				date1904 = trim_xml_space(attribute(element.attributes, "date1904") ?? "0")
				return Ok({ ..state, system: if (date1904 == "true" or date1904 == "1") Date1904 else Date1900 })
			}
			read = read_sheet(workbook_part.path, relationships, source, element)?
			name = match read {
				Ok(sheet) => sheet.name
				Err(NotWorksheet(other)) => other
			}
			# Every kind of sheet shares one namespace of names, compared
			# as Excel compares them, without regard to case.
			key = Archive.ascii_lowercase(name)
			if state.names.contains(key) {
				return Err(InvalidSheet({ part: workbook_part.path, problem: DuplicateName(name) }))
			}
			names = state.names.insert(key)
			match read {
				Ok(sheet) => Ok({ ..state, sheets: state.sheets.append(sheet), names })
				Err(_) => Ok({ ..state, names })
			}
		},
	)?
	worksheets = listed.sheets
	strings = match relation_by_type(workbook_rels.path, relationships, "sharedStrings")? {
		Ok(rel) => {
			path = resolve_target(workbook_part.path, rel)?
			part = read_part(source, limits, path, MaxSharedStringsBytes)?
			read_shared_strings(part, limits)?
		}
		Err(_) => []
	}
	formats = match relation_by_type(workbook_rels.path, relationships, "styles")? {
		Ok(rel) => {
			path = resolve_target(workbook_part.path, rel)?
			part = read_part(source, limits, path, MaxMetadataBytes)?
			read_formats(part, limits)?
		}
		Err(_) => []
	}
	# Without a stylesheet, the one cell format is the default, General.
	context = { strings, formats: if (formats.is_empty()) [general_format] else formats, system: listed.system }
	metadata = { workbook: workbook_part.path, relationships: workbook_rels.path, calc_chain: calc_chain(workbook_part.path, relationships)? }
	Ok({ archive: source, worksheets, sheet_index: index_sheet_names(worksheets), context, metadata })
}

# The metadata walk already validated the names and resolved every worksheet.
index_sheet_names : List(SheetEntry) -> SheetIndex
index_sheet_names = |worksheets| {
	if worksheets.len() < 64 {
		return Linear
	}
	var $names = Dict.with_capacity(worksheets.len())
	var $at = 0.U64
	for sheet in worksheets {
		$names = $names.insert(Archive.ascii_lowercase(sheet.name), $at)
		$at = $at + 1
	}
	Indexed(Box.box($names))
}

Relationship : { kind : Str, target : Str, mode : Str }

NamespaceFamily : [Spreadsheet, Relationships]

relationships_ns : Str
relationships_ns = "http://schemas.openxmlformats.org/package/2006/relationships"

sheet_ns : Str
sheet_ns = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

strict_sheet_ns : Str
strict_sheet_ns = "http://purl.oclc.org/ooxml/spreadsheetml/main"

office_rel_ns : Str
office_rel_ns = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

strict_office_rel_ns : Str
strict_office_rel_ns = "http://purl.oclc.org/ooxml/officeDocument/relationships"

in_family : Xml.Namespaced.Name, NamespaceFamily -> Bool
in_family = |name, family|
	match family {
		Spreadsheet => name.namespace == Uri(sheet_ns) or name.namespace == Uri(strict_sheet_ns)
		Relationships => name.namespace == Uri(relationships_ns)
	}

is_sheet_name : Xml.Namespaced.Name, Str -> Bool
is_sheet_name = |name, local| name.local == local and in_family(name, Spreadsheet)

read_part : Archive, Xlsx.Limits, Str, [MaxMetadataBytes, MaxWorksheetBytes, MaxSharedStringsBytes] -> Try(Part, Failure)
read_part = |source, limits, requested, which| {
	{ limit, max } = match which {
		MaxMetadataBytes => { limit: MaxMetadataBytes, max: limits.max_metadata_bytes }
		MaxWorksheetBytes => { limit: MaxWorksheetBytes, max: limits.max_worksheet_bytes }
		MaxSharedStringsBytes => { limit: MaxSharedStringsBytes, max: limits.max_shared_strings_bytes }
	}
	extracted = match Archive.extract(source, requested, max) {
		Ok(found) => found
		Err(TooLarge({ part })) => return Err(LimitExceeded({ limit, max, at: Part(part) }))
		Err(InvalidArchive(problem)) => return Err(InvalidArchive(problem))
		Err(MissingPart(name)) => return Err(MissingPart(name))
	}
	text = xml_text(extracted.content) ? |_| InvalidXmlEncoding(extracted.part)
	Ok({ path: extracted.part, text })
}

# OPC XML can be UTF-8 or UTF-16. The latter announces byte order with its
# BOM; transcode only in that case, leaving the usual UTF-8 input in place.
xml_text : List(U8) -> Try(Str, [InvalidEncoding])
xml_text = |bytes| {
	match (bytes.get(0), bytes.get(1)) {
		(Ok(0xFF), Ok(0xFE)) | (Ok(0xFE), Ok(0xFF)) => Str.from_utf16_bom(bytes).map_err(|_| InvalidEncoding)
		_ => Str.from_utf8(bytes).map_err(|_| InvalidEncoding)
	}
}

archive_failure : Archive.OpenError, Xlsx.Limits -> Failure
archive_failure = |error, limits|
	match error {
		InvalidArchive(problem) => InvalidArchive(problem)
		TooManyEntries => LimitExceeded({ limit: MaxEntries, max: limits.max_entries, at: Package })
		DuplicatePart(name) => DuplicatePart(name)
		MissingPart(name) => MissingPart(name)
	}

# Everything a read can report. Opening and reading rows each report the
# part of it their own path can produce.
Failure : [
	InvalidArchive(Xlsx.ArchiveProblem),
	LimitExceeded({ limit : Xlsx.Limit, max : U64, at : [Package, Part(Str)] }),
	DuplicatePart(Str),
	MissingPart(Str),
	InvalidPartTarget({ source : Str, target : Str }),
	InvalidXmlEncoding(Str),
	InvalidXml({ part : Str, line : U64, column : U64, problem : Str }),
	UnexpectedRoot({ part : Str, expected : Str }),
	MissingWorkbook,
	MissingRelationship({ part : Str, id : Str }),
	InvalidRelationship({ part : Str, problem : [MissingId, MissingType(Str), MissingTarget(Str)] }),
	DuplicateRelationship({ part : Str, id : Str }),
	DuplicateRelationshipType({ part : Str, kind : Str }),
	InvalidSheet({ part : Str, problem : [MissingName, DuplicateName(Str), MissingRelationshipId(Str), InvalidState({ name : Str, state : Str })] }),
	InvalidStylesheet({ part : Str, problem : [MissingNumberFormatId, InvalidNumberFormatId(Str), MissingFormatCode(U32)] }),
	InvalidContainer({ part : Str, name : Str, reason : [Missing, Duplicate] }),
	UnsupportedWorksheetMarkup({ part : Str }),
	InvalidRow({ part : Str, number : Str, reason : [Number, Order] }),
	InvalidCell({ part : Str, reference : Str, reason : [Reference, Order, Style, Value, Type, SharedStringIndex, Formula] }),
]

# Metadata is walked without worksheet containers and has no rows or cells.
open_error : Failure -> Xlsx.OpenError
open_error = |failure|
	match failure {
		InvalidArchive(problem) => InvalidArchive(problem)
		LimitExceeded(exceeded) => LimitExceeded(exceeded)
		DuplicatePart(name) => DuplicatePart(name)
		MissingPart(name) => MissingPart(name)
		InvalidPartTarget(target) => InvalidPartTarget(target)
		InvalidXmlEncoding(part) => InvalidXmlEncoding(part)
		InvalidXml(problem) => InvalidXml(problem)
		UnexpectedRoot(root) => UnexpectedRoot(root)
		MissingWorkbook => MissingWorkbook
		MissingRelationship(rel) => MissingRelationship(rel)
		InvalidRelationship(rel) => InvalidRelationship(rel)
		DuplicateRelationship(rel) => DuplicateRelationship(rel)
		DuplicateRelationshipType(rel) => DuplicateRelationshipType(rel)
		InvalidSheet(sheet) => InvalidSheet(sheet)
		InvalidStylesheet(problem) => InvalidStylesheet(problem)
		InvalidContainer(_) | UnsupportedWorksheetMarkup(_) | InvalidRow(_) | InvalidCell(_) =>
			crash "roc-xlsx bug: reading workbook metadata reported a worksheet error"
	}

# A worksheet part was found when the workbook was opened, and reading it
# resolves no relationships.
rows_error : Failure -> Xlsx.RowsError
rows_error = |failure|
	match failure {
		InvalidArchive(problem) => InvalidArchive(problem)
		LimitExceeded(exceeded) => LimitExceeded(exceeded)
		InvalidXmlEncoding(part) => InvalidXmlEncoding(part)
		InvalidXml(problem) => InvalidXml(problem)
		UnexpectedRoot(root) => UnexpectedRoot(root)
		InvalidContainer(container) => InvalidContainer(container)
		UnsupportedWorksheetMarkup(markup) => UnsupportedWorksheetMarkup(markup)
		InvalidRow(row) => InvalidRow(row)
		InvalidCell(cell) => InvalidCell(cell)
		DuplicatePart(_) | MissingPart(_) | InvalidPartTarget(_) | MissingWorkbook | MissingRelationship(_) | InvalidRelationship(_) | DuplicateRelationship(_) | DuplicateRelationshipType(_) | InvalidSheet(_) | InvalidStylesheet(_) =>
			crash "roc-xlsx bug: reading worksheet rows reported a metadata error"
	}

# XML reader failures, located in the part being read.
xml_failure : Str, Xml.Namespaced.ReadError -> Failure
xml_failure = |part, error|
	match error {
		InvalidXml(Parser.Diagnostic.{ problem, location, .. }) =>
			match problem {
				LimitExceeded({ resource: Depth, max, .. }) => LimitExceeded({ limit: MaxXmlDepth, max, at: Part(part) })
				LimitExceeded({ resource: Elements, max, .. }) => LimitExceeded({ limit: MaxXmlElements, max, at: Part(part) })
				LimitExceeded({ resource: Attributes, max, .. }) => LimitExceeded({ limit: MaxXmlAttributes, max, at: Part(part) })
				_ => located_xml_failure(part, location, xml_message(problem))
			}
		InvalidNamespace(Parser.Diagnostic.{ problem, location, .. }) => located_xml_failure(part, location, namespace_message(problem))
	}

located_xml_failure : Str, Parser.Location, Str -> Failure
located_xml_failure = |part, location, problem| {
	{ line, column } = xml_location(location)
	InvalidXml({ part, line, column, problem })
}

xml_location : Parser.Location -> { line : U64, column : U64 }
xml_location = |location| Parser.Diagnostic.line_column(location) ?? { line: 0, column: 0 }

# Keep the explanations from before the parser returned structured problems.
xml_message : Xml.Problem -> Str
xml_message = |problem|
	match problem {
		UnexpectedEventAfterRoot => "internal error: an event after the root element"
		MissingRootEvent => "internal error: the document did not start with its root element"
		MissingRootElement | ExpectedRoot => "expected a root element"
		TrailingContent => "unexpected content after the root element"
		RootText => "expected a root element, but found text"
		DoctypeUnsupported => "document type declarations are not supported"
		UnclosedElement(name) => "expected </${name}> before the end of the document"
		UnclosedCData => "unterminated CDATA section"
		ExpectedMarkupDeclaration => "expected a comment or CDATA section after '<!'"
		ForbiddenCDataEnd => "']]>' is not allowed in character data"
		ExpectedEndTagName => "expected an element name in the end tag"
		EndTagMismatch({ actual, expected }) => "end tag </${actual}> does not match start tag <${expected}>"
		ExpectedEndTagClose => "expected '>' to close the end tag"
		ExpectedVersion => "expected version information in the XML declaration"
		ExpectedQuotedVersion => "expected a quoted XML version"
		BadVersion => "expected an XML version of the form 1.x"
		VersionOverflow => "the XML version number is too large"
		ExpectedVersionEndQuote => "expected the XML version to end with a matching quote"
		ExpectedEncodingSpace => "expected whitespace before the encoding declaration"
		ExpectedQuotedEncoding => "expected a quoted encoding name"
		BadEncodingStart => "encoding names must start with a letter"
		ExpectedEncodingEndQuote => "expected the encoding name to end with a matching quote"
		ExpectedStandaloneSpace => "expected whitespace before the standalone declaration"
		ExpectedQuotedStandalone => "expected a quoted standalone value"
		BadStandalone => "standalone must be \"yes\" or \"no\""
		ExpectedStandaloneEndQuote => "expected the standalone value to end with a matching quote"
		ExpectedDeclarationClose => "expected '?>' to close the XML declaration"
		ExpectedEquals => "expected '='"
		CommentDoubleHyphen => "'--' is not allowed inside a comment"
		UnclosedComment => "unterminated comment"
		ExpectedInstructionTarget => "expected a processing instruction target"
		DeclarationNotAtStart => "the XML declaration is only allowed at the very start of the document"
		ReservedInstructionTarget(_) => "processing instruction targets matching 'xml' are reserved"
		NamespacedInstructionTarget(_) => "processing instruction targets may not contain ':' when namespaces are processed"
		ExpectedInstructionSpace(_) => "expected whitespace after the processing instruction target"
		UnclosedInstruction => "unterminated processing instruction"
		ExpectedStartTagName => "expected an element name after '<'"
		ExpectedStartTagClose(name) => "expected '>' to close the start tag <${name}>"
		ExpectedStartTagSpace(name) => "expected whitespace, '>' or '/>' in the start tag <${name}>"
		ExpectedAttributeName(name) => "expected an attribute name, '>' or '/>' in the start tag <${name}>"
		DuplicateAttribute(name) => "duplicate attribute ${name}"
		ExpectedQuotedAttribute => "attribute values must be quoted"
		AttributeContainsLt => "'<' is not allowed in attribute values"
		UnclosedAttribute => "unterminated attribute value"
		ExpectedReference => "'&' must start a reference; write &amp; for a literal ampersand"
		ExpectedEntitySemicolon => "expected ';' to end the entity reference"
		UnknownEntity(name) => "undeclared entity &${name};"
		ExpectedCharacterDigits(Decimal) => "expected decimal digits in the character reference"
		ExpectedCharacterDigits(Hexadecimal) => "expected hexadecimal digits in the character reference"
		ExpectedCharacterSemicolon => "expected ';' to end the character reference"
		InvalidCharacterReference(_) => "character reference to a character that is not allowed in XML"
		InvalidUtf8 => "invalid UTF-8"
		InvalidCharacter(code) => "character U+${xml_code_point(code)} is not allowed in XML"
		_ => Str.inspect(problem)
	}

xml_code_point : U32 -> Str
xml_code_point = |code| {
	var $digits = []
	var $remaining = code
	while $remaining > 0 or $digits.len() < 4 {
		$digits = $digits.prepend(hex_digit($remaining % 16))
		$remaining = $remaining // 16
	}
	Str.from_utf8_lossy($digits)
}

namespace_message : Xml.Namespaced.Problem -> Str
namespace_message = |problem|
	match problem {
		UndeclaredPrefix(prefix) => "undeclared namespace prefix ${prefix}"
		ReservedPrefix(prefix) => "reserved namespace prefix ${prefix}"
		ReservedNamespace(uri) => "reserved namespace ${uri}"
		EmptyNamespace(prefix) => "empty namespace for prefix ${prefix}"
		NotAQName(name) => "not a qualified name: ${name}"
		DuplicateAttribute(name) => "duplicate attribute ${name.local}"
	}

attribute : List(Xml.Namespaced.Attribute), Str -> Try(Str, [Missing])
attribute = |attributes, local| {
	found = attributes.find_first(|item| item.name.namespace == NoNamespace and item.name.local == local) ? |_| Missing
	Ok(found.value)
}

read_relationships : Part, Xlsx.Limits -> Try(Dict(Str, Relationship), Failure)
read_relationships = |part, limits|
	fold_elements(
		part,
		limits,
		Relationships,
		["Relationships", "Relationship"],
		AnyContainers,
		Dict.with_capacity(8),
		|relationships, element| {
			var $id = Err(Missing)
			var $kind = Err(Missing)
			var $target = Err(Missing)
			var $mode = "Internal"
			for attr in element.attributes {
				if attr.name.namespace == NoNamespace {
					match attr.name.local {
						"Id" => {
							$id = Ok(attr.value)
						}
						"Type" => {
							$kind = Ok(attr.value)
						}
						"Target" => {
							$target = Ok(attr.value)
						}
						"TargetMode" => {
							$mode = attr.value
						}
						_ => {}
					}
				}
			}
			id = $id ? |_| InvalidRelationship({ part: part.path, problem: MissingId })
			kind = $kind ? |_| InvalidRelationship({ part: part.path, problem: MissingType(id) })
			target = $target ? |_| InvalidRelationship({ part: part.path, problem: MissingTarget(id) })
			previous_count = relationships.len()
			updated = relationships.insert(id, { kind, target, mode: $mode })
			if updated.len() == previous_count {
				return Err(DuplicateRelationship({ part: part.path, id }))
			}
			Ok(updated)
		},
	)

relation_by_type : Str, Dict(Str, Relationship), Str -> Try(Try(Relationship, [Missing]), Failure)
relation_by_type = |path, relationships, kind| {
	wanted = "${office_rel_ns}/${kind}"
	wanted_strict = "${strict_office_rel_ns}/${kind}"
	var $found = Err(Missing)
	for (_, rel) in relationships.to_list() {
		if rel.kind == wanted or rel.kind == wanted_strict {
			if $found.is_ok() {
				return Err(DuplicateRelationshipType({ part: path, kind }))
			}
			$found = Ok(rel)
		}
	}
	Ok($found)
}

split_name : Str -> { directory : Str, file : Str }
split_name = |path| {
	match path.split_last("/") {
		Ok({ before, after }) => { directory: "${before}/", file: after }
		Err(_) => { directory: "", file: path }
	}
}

relationship_part : Str -> Str
relationship_part = |source| {
	{ directory, file } = split_name(source)
	"${directory}_rels/${file}.rels"
}

resolve_target : Str, Relationship -> Try(Str, Failure)
resolve_target = |source, rel| {
	target = trim_xml_space(rel.target)
	invalid = InvalidPartTarget({ source, target: rel.target })
	if rel.mode != "Internal" or target.is_empty() or target.starts_with("//") or target.contains("#") or target.contains("?") or target.contains("\\") {
		return Err(invalid)
	}
	# A colon in the first segment of a relative reference indicates a URI
	# scheme. Later segments, and segments of an absolute path, may use it.
	first = match target.split_first("/") {
		Ok({ before, .. }) => before
		Err(_) => target
	}
	if first.contains(":") {
		return Err(invalid)
	}
	path = if (target.starts_with("/")) target else "${split_name(source).directory}${target}"
	part_path = path.drop_prefix("/")
	components = part_path.split_on("/")
	if components.all(|segment| !segment.is_empty() and segment != "." and segment != "..") {
		return Ok(part_path)
	}
	# A final dot segment resolves to a directory, never to a part. Likewise,
	# dropping empty components would let an invalid URI alias a real part.
	last = components.last() ?? ""
	if last == "." or last == ".." {
		return Err(invalid)
	}
	var $segments = List.with_capacity(8)
	for segment in components {
		if segment.is_empty() {
			return Err(invalid)
		}
		if segment == ".." {
			if $segments.is_empty() {
				return Err(invalid)
			}
			$segments = List.drop_last($segments, 1)
		} else if segment != "." {
			$segments = $segments.append(segment)
		}
	}
	if $segments.is_empty() {
		Err(invalid)
	} else {
		Ok(Str.join_with($segments, "/"))
	}
}

## Relationship references resolve within the package and preserve URI path segments.
expect {
	source = "xl/workbook.xml"
	target_for = |target| resolve_target(source, { kind: "", target, mode: "Internal" })
	rejects = |target| target_for(target) == Err(InvalidPartTarget({ source, target }))
	target_for(" worksheets/q:1.xml ") == Ok("xl/worksheets/q:1.xml")
		and target_for("/q:1.xml") == Ok("q:1.xml")
		and target_for("../sheets/./q.xml") == Ok("sheets/q.xml")
		and ["http:q.xml", "/", "//xl/q.xml", "sheets//q.xml", "sheets/.", "sheets/x/..", "../../q.xml"].all(rejects)
}

read_sheet : Str, Dict(Str, Relationship), Archive, ElementData -> Try(Try(SheetEntry, [NotWorksheet(Str)]), Failure)
read_sheet = |path, relationships, source, element| {
	raw_name = attribute(element.attributes, "name") ? |_| InvalidSheet({ part: path, problem: MissingName })
	name = decode_xstring(raw_name)
	rel_attr = element.attributes.find_first(|item| item.name.local == "id" and (item.name.namespace == Uri(office_rel_ns) or item.name.namespace == Uri(strict_office_rel_ns))) ? |_| InvalidSheet({ part: path, problem: MissingRelationshipId(name) })
	state = attribute(element.attributes, "state") ?? "visible"
	visibility = match state {
		"visible" => Visible
		"hidden" => Hidden
		"veryHidden" => VeryHidden
		_ => return Err(InvalidSheet({ part: path, problem: InvalidState({ name, state }) }))
	}
	# Excel writes an empty id for a sheet it keeps no part for, such as a
	# macro module sheet, and opens it as an empty worksheet.
	if trim_xml_space(rel_attr.value).is_empty() {
		return Ok(Ok({ name, part: NoPart, visibility }))
	}
	rel = relationships.get(rel_attr.value) ? |_| MissingRelationship({ part: path, id: rel_attr.value })
	if rel.kind != "${office_rel_ns}/worksheet" and rel.kind != "${strict_office_rel_ns}/worksheet" {
		return Ok(Err(NotWorksheet(name)))
	}
	resolved = resolve_target(path, rel)?
	part = source.part_name(resolved)?
	Ok(Ok({ name, part: Part(part), visibility }))
}

# Match a path from the document root, handing only each selected subtree to
# the caller. Rows and shared strings are parsed one at a time. Xml.Namespaced.element
# reuses the bindings in scope for subtrees without their own declarations.
ElementData : {
	name : Xml.Namespaced.Name,
	attributes : List(Xml.Namespaced.Attribute),
	children : List(WorksheetNode),
}

WorksheetNode := [Branch(WorksheetHead, List(WorksheetNode)), Leaf(WorksheetHead, Str), Text(Str)]

WorksheetKind : [CellNode, CellValueNode, ValueNode, FormulaNode, InlineNode, TextNode, RunNode, AlternateContentNode, FallbackNode, OtherNode]

WorksheetHead : { kind : WorksheetKind, attributes : WorksheetAttributes }

WorksheetAttributes : [Expanded(List(Xml.Namespaced.Attribute)), Unqualified(List(Xml.Attribute))]

compatibility_kind : Xml.Namespaced.Name -> WorksheetKind
compatibility_kind = |name| {
	if is_alternate_content(name) {
		AlternateContentNode
	} else if name.local == "Fallback" and name.namespace == Uri(markup_compatibility_ns) {
		FallbackNode
	} else {
		OtherNode
	}
}

compatibility_local_kind : Str -> WorksheetKind
compatibility_local_kind = |local| match local {
	"AlternateContent" => AlternateContentNode
	"Fallback" => FallbackNode
	_ => OtherNode
}

spreadsheet_local_kind : Str -> WorksheetKind
spreadsheet_local_kind = |local| match local {
	"c" => CellNode
	"v" => ValueNode
	"f" => FormulaNode
	"is" => InlineNode
	"t" => TextNode
	"r" => RunNode
	_ => OtherNode
}

worksheet_head : Xml.Namespaced.Name, List(Xml.Namespaced.Binding), List(Xml.Namespaced.Attribute) -> WorksheetHead
worksheet_head = |name, _, attributes| {
	kind = spreadsheet_local_kind(name.local)
	{ kind: if (kind == OtherNode) compatibility_kind(name) else if (in_family(name, Spreadsheet)) kind else OtherNode, attributes: Expanded(attributes) }
}

WorksheetScope : [SpreadsheetScope, CompatibilityScope, OtherScope]

# Preparation classifies the actual namespace of each eligible name.
worksheet_scope : Xml.Namespaced.Namespace -> WorksheetScope
worksheet_scope = |namespace| {
	if namespace == Uri(sheet_ns) or namespace == Uri(strict_sheet_ns) {
		SpreadsheetScope
	} else if namespace == Uri(markup_compatibility_ns) {
		CompatibilityScope
	} else {
		OtherScope
	}
}

# A cell can keep lexical attributes when every one is modeled. The
# namespace determines its kind independently of the spelling of its prefix.
worksheet_prepared_head : WorksheetScope, [Unprefixed, Prefix(Str)], Str, List(Xml.Attribute) -> Try(WorksheetHead, [UseExpanded])
worksheet_prepared_head = |scope, _, local, attributes| {
	kind = match scope {
		SpreadsheetScope => spreadsheet_local_kind(local)
		CompatibilityScope => compatibility_local_kind(local)
		OtherScope => OtherNode
	}
	if attributes.is_empty() {
		Ok({ kind, attributes: Expanded([]) })
	} else if kind == CellNode and attributes.all(|item| item.name == "r" or item.name == "s" or item.name == "t") {
		Ok({ kind, attributes: Unqualified(attributes) })
	} else {
		Err(UseExpanded)
	}
}

# Only cells using the three modeled attributes take the unqualified path.
expanded_attributes : WorksheetAttributes -> List(Xml.Namespaced.Attribute)
expanded_attributes = |attributes| match attributes {
	Expanded(items) => items
	Unqualified(_) => []
}

worksheet_projection = {
	head: worksheet_head,
	text: |value| Text(value),
	branch: |head, children| Branch(head, children),
	leaf: |head, child| match child {
		Text(value) => Leaf(head, value)
		Leaf(value_head, value) if head.kind == CellNode and value_head.kind == ValueNode =>
			Leaf({ ..head, kind: CellValueNode }, value)
		_ => Branch(head, [child])
	},
}

# Convert only rows selected from an already validated alternate wrapper.
adapt_xml_node : Xml.Namespaced.Node -> WorksheetNode
adapt_xml_node = |node| match node {
	Text(value) => Text(value)
	Element(item) => Branch(worksheet_head(item.name, item.bindings, item.attributes), item.children.map(adapt_xml_node))
}

node_kind : WorksheetNode -> WorksheetKind
node_kind = |node| match node {
	Branch(head, _) | Leaf(head, _) => head.kind
	Text(_) => OtherNode
}

node_children : WorksheetNode -> List(WorksheetNode)
node_children = |node| match node {
	Branch(_, children) => children
	_ => []
}

# A resumable walk over the elements at the end of `names`. The pull reader
# and the match position are carried between elements, so a caller can stop
# after any element without the rest of the part being read.
Walker : {
	reader : Xml.Namespaced.Reader,
	part : Str,
	family : NamespaceFamily,
	names : List(Str),
	check_worksheet : Bool,
	depth : U64,
	matched : U64,
	saw_container : Bool,
	worksheet_alternate : Bool,
	pending : List(ElementData),
}

walker : Part, Xlsx.Limits, NamespaceFamily, List(Str), [WorksheetGrid, AnyContainers] -> Try(Walker, Failure)
walker = |part, limits, family, names, containers| {
	props : Xml.ReaderProps
	props = { max_depth: limits.max_xml_depth, max_elements: limits.max_xml_elements, max_attributes: limits.max_xml_attributes }
	reader = Xml.Namespaced.reader(part.text, props) ? |error| xml_failure(part.path, error)
	Ok({
		reader,
		part: part.path,
		family,
		names,
		check_worksheet: containers == WorksheetGrid,
		depth: 0,
		matched: 0,
		saw_container: Bool.False,
		worksheet_alternate: Bool.False,
		pending: [],
	})
}

walk_next : Walker -> Try([Found(ElementData, Walker), Finished], Failure)
walk_next = |state| walk_next_for(state, PrimaryOnly)

WalkTargets : [PrimaryOnly, WorkbookProperties, StyleFormats]

walk_next_for : Walker, WalkTargets -> Try([Found(ElementData, Walker), Finished], Failure)
walk_next_for = |state, selection| {
	# Elements of an AlternateContent's selected branch come first.
	match state.pending.first() {
		Ok(first) => return Ok(Found(first, { ..state, pending: state.pending.drop_first(1) }))
		Err(_) => {}
	}
	path = state.part
	var $names = state.names
	check_worksheet = state.check_worksheet
	# The container is the element immediately above the nodes we deliver.
	parent_depth = $names.len() - 2
	parent_name = $names.get(parent_depth) ?? ""
	wrap_xml_error = |error| xml_failure(path, error)
	var $reader = state.reader
	var $depth = state.depth
	var $matched = state.matched
	var $saw_container = state.saw_container
	var $worksheet_alternate = state.worksheet_alternate
	while Bool.True {
		match $reader.next() {
			Event(Start(start), rest) => {
				if selection == StyleFormats and $depth == 1 and $matched == 1 and in_family(start.name, state.family) {
					if start.name.local == "numFmts" {
						$names = ["styleSheet", "numFmts", "numFmt"]
					} else if start.name.local == "cellXfs" {
						$names = ["styleSheet", "cellXfs", "xf"]
					}
				}
				matches = $depth == $matched and in_family(start.name, state.family) and $names.get($matched) == Ok(start.name.local)
				# Workbook properties are siblings of the sheets container.
				properties_site = selection == WorkbookProperties and $depth == 1 and $matched == 1
				properties = properties_site and in_family(start.name, state.family) and start.name.local == "workbookPr"
				if properties or (matches and $matched + 1 == $names.len()) {
					target = if selection == StyleFormats {
						# Style entries only need the attributes, but a malformed
						# descendant still takes priority over a format-id error.
						read_style_start(rest, { name: start.name, attributes: start.attributes, children: [] })
					} else if check_worksheet {
						match rest.element_with_prepared_leaf(worksheet_projection, worksheet_scope, worksheet_prepared_head) {
							Element(Branch(head, children), next) => Element({ name: start.name, attributes: expanded_attributes(head.attributes), children }, next)
							Failed(error) => Failed(error)
							_ => NotAfterStart
						}
					} else {
						# A directly matched metadata node needs only its root.
						match rest.element() {
							Element(Element(item), next) => Element({ name: item.name, attributes: item.attributes, children: [] }, next)
							Failed(error) => Failed(error)
							_ => NotAfterStart
						}
					}
					match target {
						Element(item, next) => {
							resumed = {
								..state,
								reader: next,
								names: $names,
								depth: $depth,
								matched: $matched,
								saw_container: $saw_container,
								worksheet_alternate: $worksheet_alternate,
							}
							return Ok(Found(item, resumed))
						}
						Failed(error) => return Err(wrap_xml_error(error))
						_ => {
							{ line, column } = xml_location(rest.metadata().location)
							return Err(InvalidXml({ part: path, line, column, problem: "expected an element after its start tag" }))
						}
					}
				} else {
					if matches {
						if check_worksheet and $matched == parent_depth {
							if $saw_container {
								return Err(InvalidContainer({ part: path, name: parent_name, reason: Duplicate }))
							}
							$saw_container = Bool.True
						}
						$matched = $matched + 1
					} else if $depth == 0 {
						return Err(UnexpectedRoot({ part: path, expected: $names.first() ?? "" }))
					} else if check_worksheet and $depth == $matched and $matched == parent_depth and is_alternate_content(start.name) {
						# This may wrap non-grid content such as a drawing.
						# Only require a diagnosis here when the grid is absent.
						$worksheet_alternate = Bool.True
					}
					if (properties_site or ($depth == $matched and $matched + 1 == $names.len())) and is_alternate_content(start.name) {
						# Alternate content where the delivered elements stand
						# contributes the elements of its selected branch.
						match rest.element() {
							Element(node, next) => {
								target = if (properties_site) "workbookPr" else $names.last() ?? ""
								found = select_xml([node]).keep_oks(
									|child|
										match child {
											Element(item) if in_family(item.name, state.family) and item.name.local == target => {
												children = if (check_worksheet) item.children.map(adapt_xml_node) else []
												Ok({ name: item.name, attributes: item.attributes, children })
											}
											_ => Err(Skipped)
										},
								)
								resumed = { ..state, reader: next, names: $names, depth: $depth, matched: $matched, saw_container: $saw_container, worksheet_alternate: $worksheet_alternate }
								match found.first() {
									Ok(first) => return Ok(Found(first, { ..resumed, pending: found.drop_first(1) }))
									Err(_) => {
										$reader = next
									}
								}
							}
							Failed(error) => return Err(wrap_xml_error(error))
							_ => {
								{ line, column } = xml_location(rest.metadata().location)
								return Err(InvalidXml({ part: path, line, column, problem: "expected an element after its start tag" }))
							}
						}
					} else {
						$depth = $depth + 1
						$reader = rest
					}
				}
			}
			Event(Text(_), rest) => {
				$reader = rest
			}
			Event(End(_), rest) => {
				if $depth == $matched {
					$matched = $matched - 1
				}
				$depth = $depth - 1
				$reader = rest
			}
			Done => {
				if check_worksheet and !$saw_container {
					if $worksheet_alternate {
						return Err(UnsupportedWorksheetMarkup({ part: path }))
					}
					return Err(InvalidContainer({ part: path, name: parent_name, reason: Missing }))
				}
				return Ok(Finished)
			}
			Failed(error) => return Err(wrap_xml_error(error))
		}
	}
}

read_style_start : Xml.Namespaced.Reader, ElementData -> [Element(ElementData, Xml.Namespaced.Reader), Failed(Xml.Namespaced.ReadError), NotAfterStart]
read_style_start = |after_start, item| {
	var $reader = after_start
	var $depth = 1.U64
	while Bool.True {
		match $reader.next() {
			Event(Start(_), rest) => {
				$depth = $depth + 1
				$reader = rest
			}
			Event(Text(_), rest) => {
				$reader = rest
			}
			Event(End(_), rest) => {
				$depth = $depth - 1
				if $depth == 0 {
					return Element(item, rest)
				}
				$reader = rest
			}
			Failed(error) => return Failed(error)
			Done => return NotAfterStart
		}
	}
}

worksheet_walker : Archive, Xlsx.Limits, Str -> Try(Walker, Failure)
worksheet_walker = |archive, limits, worksheet| {
	part = read_part(archive, limits, worksheet, MaxWorksheetBytes)?
	walker(part, limits, Spreadsheet, ["worksheet", "sheetData", "row"], WorksheetGrid)
}

# Fold over every element a walk delivers, for parts read in one go.
fold_elements : Part, Xlsx.Limits, NamespaceFamily, List(Str), [WorksheetGrid, AnyContainers], a, (a, ElementData -> Try(a, Failure)) -> Try(a, Failure)
fold_elements = |part, limits, family, names, containers, initial, step|
	fold_walk(walker(part, limits, family, names, containers)?, PrimaryOnly, initial, step)

fold_walk : Walker, WalkTargets, a, (a, ElementData -> Try(a, Failure)) -> Try(a, Failure)
fold_walk = |start, selection, initial, step| {
	var $walker = start
	var $acc = initial
	while Bool.True {
		match walk_next_for($walker, selection)? {
			Found(item, next) => {
				$acc = step($acc, item)?
				$walker = next
			}
			Finished => return Ok($acc)
		}
	}
}

# The state of a row iterator. The worksheet is inflated on the first step,
# and a failure ends the iteration after it is reported.
RowState : [Unopened, Reading({ walker : Walker, previous : U32 }), Ended]

next_row : Context, Walker, U32 -> Try((Try(Xlsx.Row, Xlsx.RowsError), RowState), [NoMore])
next_row = |context, current, previous|
	match walk_next(current) {
		Ok(Found(element, rest)) =>
			match read_row(current.part, context, previous, element) {
				Ok(row) => Ok((Ok(row), Reading({ walker: rest, previous: row.number })))
				Err(failure) => Ok((Err(rows_error(failure)), Ended))
			}
		Ok(Finished) => Err(NoMore)
		Err(failure) => Ok((Err(rows_error(failure)), Ended))
	}

markup_compatibility_ns : Str
markup_compatibility_ns = "http://schemas.openxmlformats.org/markup-compatibility/2006"

is_alternate_content : Xml.Namespaced.Name -> Bool
is_alternate_content = |name| name.local == "AlternateContent" and name.namespace == Uri(markup_compatibility_ns)

# Markup compatibility (ECMA-376 Part 3, 10.2): a consumer takes the first
# Choice whose required namespaces it understands, else the Fallback. This
# reader understands SpreadsheetML and none of the extensions a Choice exists
# to require, so it takes the Fallback, if any, in place of each
# AlternateContent, and nothing without one.
selected : List(WorksheetNode) -> List(WorksheetNode)
selected = |children| select_nodes(children, node_kind, node_children)

select_xml : List(Xml.Namespaced.Node) -> List(Xml.Namespaced.Node)
select_xml = |children| {
	kind = |node| match node {
		Element(item) => compatibility_kind(item.name)
		Text(_) => OtherNode
	}
	children_of = |node| match node {
		Element(item) => item.children
		Text(_) => []
	}
	select_nodes(children, kind, children_of)
}

select_nodes : List(node), (node -> WorksheetKind), (node -> List(node)) -> List(node)
select_nodes = |children, kind, children_of| {
	alternate = |child| kind(child) == AlternateContentNode
	match children {
		[] => return children
		[child] if !alternate(child) => return children
		_ => {}
	}
	if !children.any(alternate) {
		return children
	}
	var $out = List.with_capacity(children.len())
	for child in children {
		if alternate(child) {
			for branch in children_of(child) {
				if kind(branch) == FallbackNode {
					$out = $out.concat(select_nodes(children_of(branch), kind, children_of))
				}
			}
		} else {
			$out = $out.append(child)
		}
	}
	$out
}

read_row : Str, Context, U32, ElementData -> Try(Xlsx.Row, Failure)
read_row = |path, context, previous, row| {
	child_count = row.children.len()
	(number, authored_suffix) = match attribute(row.attributes, "r") {
		Ok(raw) => {
			parsed = xml_u32_index(raw) ? |_| InvalidRow({ part: path, number: raw, reason: Number })
			if parsed == 0 or parsed > Coordinate.max_row {
				return Err(InvalidRow({ part: path, number: raw, reason: Number }))
			}
			# Rows are sorted and each is listed once (ECMA-376 Part 1, 18.3.1.73).
			if parsed <= previous {
				return Err(InvalidRow({ part: path, number: raw, reason: Order }))
			}
			suffix = if (child_count >= 4 and child_count < 16 and has_canonical_row_digits(raw, parsed)) raw else ""
			(parsed, suffix)
		}
		Err(_) => {
			if previous == Coordinate.max_row {
				return Err(InvalidRow({ part: path, number: (previous.to_u64() + 1).to_str(), reason: Number }))
			}
			(previous + 1, "")
		}
	}

	var $cells = List.with_capacity(child_count)
	suffix = if (child_count >= 16) number.to_str() else authored_suffix
	var $column = 0.U32
	children = selected(row.children)
	count = children.len()
	var $index = 0.U64
	while $index < count {
		match children.get($index) {
			Ok(Leaf({ kind: CellValueNode, attributes }, value)) => {
				cell = read_cell(path, context, number, suffix, $column, attributes, [], Ok(value))?
				$cells = $cells.append(cell)
				$column = cell.column
			}
			Ok(Branch(head, nodes)) if head.kind == CellNode or head.kind == CellValueNode => {
				cell = read_cell(path, context, number, suffix, $column, head.attributes, nodes, Err(Missing))?
				$cells = $cells.append(cell)
				$column = cell.column
			}
			Ok(Leaf({ kind: CellNode, attributes }, _)) => {
				cell = read_cell(path, context, number, suffix, $column, attributes, [], Err(Missing))?
				$cells = $cells.append(cell)
				$column = cell.column
			}
			_ => {}
		}
		$index = $index + 1
	}
	Ok({ number, cells: $cells })
}

# After XML index and row-bound validation, an authored spelling can only
# add bytes to the canonical digits: XML whitespace, '+', or leading zeros.
# Comparing its byte length with the minimum for that number needs no scan.
has_canonical_row_digits : Str, U32 -> Bool
has_canonical_row_digits = |raw, number| {
	match raw.count_utf8_bytes() {
		1 => Bool.True
		2 => number >= 10
		3 => number >= 100
		4 => number >= 1_000
		5 => number >= 10_000
		6 => number >= 100_000
		7 => number >= 1_000_000
		_ => Bool.False
	}
}

CellAttributes : { address : Try(Str, [Missing]), style : Try(Str, [Missing]), kind : Str }

cell_attributes : WorksheetAttributes -> CellAttributes
cell_attributes = |attributes| {
	empty = { address: Err(Missing), style: Err(Missing), kind: "n" }
	match attributes {
		Unqualified(items) => items.fold(empty, |state, item| read_cell_attribute(state, item.name, item.value))
		Expanded(items) => items.fold(
			empty,
			|state, item| {
				if item.name.namespace == NoNamespace {
					read_cell_attribute(state, item.name.local, item.value)
				} else {
					state
				}
			},
		)
	}
}

read_cell_attribute : CellAttributes, Str, Str -> CellAttributes
read_cell_attribute = |state, name, value| match name {
	"r" => { ..state, address: Ok(value) }
	"s" => { ..state, style: Ok(value) }
	"t" => { ..state, kind: value }
	_ => state
}

read_cell : Str, Context, U32, Str, U32, WorksheetAttributes, List(WorksheetNode), Try(Str, [Missing]) -> Try(Xlsx.Cell, Failure)
read_cell = |path, context, row, suffix, previous, attributes, children, known_raw| {
	{ address, style, kind } = cell_attributes(attributes)
	column = match address {
		Ok(reference) => {
			parsed_column = Coordinate.column_in_row(reference, row, suffix) ? |_| InvalidCell({ part: path, reference, reason: Reference })
			# Cells within a row are sorted by column and listed once.
			if parsed_column <= previous {
				return Err(InvalidCell({ part: path, reference, reason: Order }))
			}
			parsed_column
		}
		Err(_) => {
			next = previous + 1
			if next > Coordinate.max_column {
				return Err(InvalidCell({ part: path, reference: Coordinate.reference({ row, column: next }), reason: Reference }))
			}
			next
		}
	}

	invalid = |reason| InvalidCell({ part: path, reference: address ?? Coordinate.reference({ row, column }), reason })
	xf = match style {
		Ok(raw) => xml_u32_index(raw) ? |_| invalid(Style)
		Err(_) => 0
	}
	# The index names one of the stylesheet's cell formats (18.3.1.4).
	format = context.formats.get(xf.to_u64()) ? |_| invalid(Style)
	cell_style = { xf, format: format.code }
	# A packed cell has exactly one validated value child.
	if known_raw.is_ok() {
		value = cell_value(context, format.is_date, kind, known_raw, "") ? invalid
		return Ok({ column, style: cell_style, value, formula: Constant })
	}
	var $formula = Constant
	var $raw = Err(Missing)
	var $inline = ""
	match children {
		[Leaf(head, text)] if head.kind == ValueNode => {
			$raw = Ok(text)
		}
		[Branch(head, nodes)] if head.kind == ValueNode => {
			$raw = Ok(text_content(nodes))
		}
		[Branch(head, nodes)] if head.kind == InlineNode => {
			$inline = rich_text(nodes)
		}
		[Leaf(head, text), Leaf(value_head, value)] if head.kind == FormulaNode and value_head.kind == ValueNode => {
			$formula = read_formula(expanded_attributes(head.attributes), text) ? |_| invalid(Formula)
			$raw = Ok(value)
		}
		[formula, value] if node_kind(formula) == FormulaNode and node_kind(value) == ValueNode => {
			$formula = formula_node(formula) ? |_| invalid(Formula)
			$raw = Ok(node_text(value))
		}
		_ => {
			for child in selected(children) {
				match child {
					Branch(head, _) | Leaf(head, _) => {
						match head.kind {
							ValueNode => {
								$raw = Ok(node_text(child))
							}
							InlineNode => {
								$inline = rich_text(node_children(child))
							}
							FormulaNode => {
								$formula = formula_node(child) ? |_| invalid(Formula)
							}
							_ => {}
						}
					}
					_ => {}
				}
			}
		}
	}
	value = cell_value(context, format.is_date, kind, $raw, $inline) ? invalid
	Ok({ column, style: cell_style, value, formula: $formula })
}

formula_node : WorksheetNode -> Try(Xlsx.Formula, [Invalid])
formula_node = |node| match node {
	Leaf(head, text) => read_formula(expanded_attributes(head.attributes), text)
	Branch(head, children) => read_formula(expanded_attributes(head.attributes), text_content(children))
	Text(_) => Err(Invalid)
}

# The formula types of ST_CellFormulaType. The calculation hints ca, aca
# and bx are not modelled.
read_formula : List(Xml.Namespaced.Attribute), Str -> Try(Xlsx.Formula, [Invalid])
read_formula = |attributes, raw| {
	# Formula text is an ST_Xstring, escaped as cell text is.
	text = decode_xstring(raw)
	# The type is a string enumeration and references are ST_Ref and
	# ST_CellRef strings, so their whitespace counts; the index and flags
	# are xsd:unsignedInt and xsd:boolean, whose whitespace collapses.
	exact = |name| attribute(attributes, name).map_err(|_| Invalid)
	attr = |name| exact(name).map_ok(trim_xml_space)
	range_attr = |name| {
		range = exact(name)?
		if (is_range(range)) Ok(range) else Err(Invalid)
	}
	cell_attr = |name| {
		reference = exact(name)?
		if (Coordinate.parse(reference).is_ok()) Ok(reference) else Err(Invalid)
	}
	match exact("t") ?? "normal" {
		"normal" => Ok(Formula(text))
		"shared" => {
			group = xml_u32_index(exact("si")?) ? |_| Invalid
			role = match exact("ref") {
				Ok(_) => Source({ text, range: range_attr("ref")? })
				Err(_) => Member
			}
			Ok(SharedFormula({ group, role }))
		}
		"array" => Ok(ArrayFormula({ text, range: range_attr("ref")? }))
		"dataTable" => {
			range = range_attr("ref")?
			input_cell = |reference, deleted| if (deleted) Deleted(reference) else Cell(reference)
			first = input_cell(cell_attr("r1")?, xml_flag(attr("del1"))?)
			input =
				if xml_flag(attr("dt2D"))? {
					RowAndColumn({ row: first, column: input_cell(cell_attr("r2")?, xml_flag(attr("del2"))?) })
				} else if xml_flag(attr("dtr"))? {
					Row(first)
				} else {
					Column(first)
				}
			Ok(DataTableFormula({ range, input }))
		}
		_ => Err(Invalid)
	}
}

# An optional xsd:boolean attribute that defaults to false.
xml_flag : Try(Str, [Invalid]) -> Try(Bool, [Invalid])
xml_flag = |value|
	match value {
		Ok("1") | Ok("true") => Ok(Bool.True)
		Ok("0") | Ok("false") | Err(_) => Ok(Bool.False)
		Ok(_) => Err(Invalid)
	}

cell_value : Context, Bool, Str, Try(Str, [Missing]), Str -> Try(Xlsx.Value, [Reference, Order, Style, Value, Type, SharedStringIndex, Formula])
cell_value = |context, is_date, kind, raw, inline| {
	match kind {
		"n" => return numeric_value(context.system, is_date, raw ?? "")
		"inlineStr" => return Ok(Text(inline))
		"str" => {
			return Ok(
				match raw {
					Ok(value) => Text(decode_xstring(value))
					Err(_) => Blank
				},
			)
		}
		"s" => {
			return match shared_string_index(raw ?? "") {
				Ok(index) => context.strings.get(index).map_ok(|content| Text(content)).map_err(|_| SharedStringIndex)
				Err(EmptyIndex) => Ok(Blank)
				Err(InvalidIndex) => Err(SharedStringIndex)
			}
		}
		"b" => {
			return match raw {
				Ok("0") | Ok("false") => Ok(Boolean(Bool.False))
				Ok("1") | Ok("true") => Ok(Boolean(Bool.True))
				Ok(other) => match trim_xml_space(other) {
					"" => Ok(Blank)
					"0" | "false" => Ok(Boolean(Bool.False))
					"1" | "true" => Ok(Boolean(Bool.True))
					_ => Err(Value)
				}
				Err(_) => Ok(Blank)
			}
		}
		_ => {}
	}

	# An empty cache carries no typed value. String caches above distinguish
	# a missing element from an explicitly cached empty string.
	value = trim_xml_space(raw ?? "")
	if value.is_empty() and (kind == "e" or kind == "d") {
		return Ok(Blank)
	}
	match kind {
		"e" => Ok(Error(cell_error(decode_xstring(value))))
		# A date cell holds an ISO 8601 date or date and time (18.17.4).
		"d" => if (is_iso_date(value)) Ok(IsoDate(value)) else Err(Value)
		_ => Err(Type)
	}
}

# Share the byte list between whitespace trimming and lexical validation.
numeric_value : [Date1900, Date1904], Bool, Str -> Try(Xlsx.Value, [Value])
numeric_value = |system, is_date, raw| {
	bytes = raw.to_utf8()
	span = xml_space_range(bytes)
	if span.len == 0 {
		return Ok(Blank)
	}

	untrimmed = span.len == bytes.len()
	digits = if (untrimmed) bytes else bytes.sublist(span)
	if !double_chars(digits) {
		return Err(Value)
	}
	value = if (untrimmed) raw else Str.from_utf8_lossy(digits)
	if !finite_double(value) {
		return Err(Value)
	}
	number = Xlsx.Number.(value)
	if is_date {
		Ok(DateTime({ serial: number, system }))
	} else {
		Ok(Number(number))
	}
}

# Worksheet numeric values are finite doubles in xsd:double's lexical
# space. Roc's float parser also accepts hexadecimal numbers and digit
# separators, so only the characters of a decimal double are let through.
is_double : Str -> Bool
is_double = |value| !value.is_empty() and double_chars(value.to_utf8()) and finite_double(value)

double_chars : List(U8) -> Bool
double_chars = |bytes| bytes.all(|byte| is_digit(byte) or byte == '.' or byte == '+' or byte == '-' or byte == 'e' or byte == 'E')

finite_double : Str -> Bool
finite_double = |value| match F64.from_str(value) {
	Ok(number) => number.is_finite()
	Err(_) => Bool.False
}

cell_error : Str -> Xlsx.CellError
cell_error = |code|
	match code {
		"#NULL!" => Null
		"#DIV/0!" => DivZero
		"#VALUE!" => BadValue
		"#REF!" => BadRef
		"#NAME?" => BadName
		"#NUM!" => BadNum
		"#N/A" => NotAvailable
		_ => Other(code)
	}

is_digit : U8 -> Bool
is_digit = |byte| byte >= '0' and byte <= '9'

# One-byte shared cache values are common with small string tables.
shared_string_index : Str -> Try(U64, [EmptyIndex, InvalidIndex])
shared_string_index = |raw| {
	if raw.count_utf8_bytes() == 1 {
		match raw.iter_utf8().next() {
			One({ item, .. }) if is_digit(item) => Ok((item - '0').to_u64())
			One({ item, .. }) if is_xml_space(item) => Err(EmptyIndex)
			_ => Err(InvalidIndex)
		}
	} else {
		xml_index(raw)
	}
}

xml_u32_index : Str -> Try(U32, [InvalidIndex])
xml_u32_index = |raw| {
	value = xml_index(raw) ? |_| InvalidIndex
	value.to_u32_try().map_err(|_| InvalidIndex)
}

# XML indexes are unsigned decimal integers. Allow the schema's leading
# plus and surrounding XML whitespace without making a trimmed string.
xml_index : Str -> Try(U64, [EmptyIndex, InvalidIndex])
xml_index = |raw| {
	bytes = raw.to_utf8()
	length = bytes.len()
	var $at = 0.U64
	var $byte = bytes.get($at) ?? 0
	while is_xml_space($byte) {
		$at = $at + 1
		$byte = bytes.get($at) ?? 0
	}
	if $at == length {
		return Err(EmptyIndex)
	}
	if $byte == '+' {
		$at = $at + 1
		$byte = bytes.get($at) ?? 0
	}
	if !is_digit($byte) {
		return Err(InvalidIndex)
	}
	cutoff = U64.highest // 10
	last_digit = U64.highest % 10
	var $value = 0.U64
	while is_digit($byte) {
		digit = ($byte - '0').to_u64()
		if $value > cutoff or ($value == cutoff and digit > last_digit) {
			return Err(InvalidIndex)
		}
		$value = $value * 10 + digit
		$at = $at + 1
		$byte = bytes.get($at) ?? 0
	}
	while $at < length {
		if !is_xml_space($byte) {
			return Err(InvalidIndex)
		}
		$at = $at + 1
		$byte = bytes.get($at) ?? 0
	}
	Ok($value)
}

expect
	xml_index("\t+00018446744073709551615\r\n") == Ok(U64.highest)
		and xml_index(" 00018446744073709551616 ") == Err(InvalidIndex)
		and xml_index("\t\n ") == Err(EmptyIndex)
		and xml_index(" + 1") == Err(InvalidIndex)
		and xml_u32_index("4294967295") == Ok(U32.highest)
		and xml_u32_index("4294967296") == Err(InvalidIndex)

## A one-byte shared cache classifies every ASCII byte like the XML scanner.
expect {
	var $byte = 0.U8
	var $matches = Bool.True
	while $byte < 128 {
		raw = Str.from_utf8([$byte])?
		$matches = $matches and shared_string_index(raw) == xml_index(raw)
		$byte = $byte + 1
	}
	$matches and ["", "+", " +000134 \t", "00", "55", "١", "18446744073709551616"].all(
		|raw| shared_string_index(raw) == xml_index(raw),
	)
}

# XML Schema collapses only space, tab, LF and CR around typed values.
trim_xml_space : Str -> Str
trim_xml_space = |text| {
	bytes = text.to_utf8()
	span = xml_space_range(bytes)
	if span.len == bytes.len() {
		text
	} else {
		Str.from_utf8_lossy(bytes.sublist(span))
	}
}

xml_space_range : List(U8) -> { start : U64, len : U64 }
xml_space_range = |bytes| {
	var $start = 0.U64
	var $end = bytes.len()
	while $start < $end and is_xml_space(bytes.get($start) ?? 0) {
		$start = $start + 1
	}
	while $start < $end and is_xml_space(bytes.get($end - 1) ?? 0) {
		$end = $end - 1
	}
	{ start: $start, len: $end - $start }
}

is_xml_space : U8 -> Bool
is_xml_space = |byte| byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r'

node_text : WorksheetNode -> Str
node_text = |node| match node {
	Leaf(_, text) | Text(text) => text
	Branch(_, children) => text_content(children)
}

text_content : List(WorksheetNode) -> Str
text_content = |children| {
	match children {
		[Text(text)] => text
		_ => {
			var $bytes = []
			for child in children {
				match child {
					Text(text) => {
						$bytes = $bytes.concat(text.to_utf8())
					}
					Branch(_, _) | Leaf(_, _) => {}
				}
			}
			Str.from_utf8_lossy($bytes)
		}
	}
}

# A text element's string. Without xml:space="preserve", its leading and
# trailing XML whitespace is not part of the text, as Excel reads it;
# escaped characters, decoded after, are kept.
xml_space_ns : Str
xml_space_ns = "http://www.w3.org/XML/1998/namespace"

preserves_space : List({ name : Xml.Namespaced.Name, value : Str }), Bool -> Bool
preserves_space = |attributes, inherited|
	match attributes.find_first(|item| item.name.local == "space" and item.name.namespace == Uri(xml_space_ns)) {
		Ok(item) => item.value == "preserve"
		Err(_) => inherited
	}

text_of : Str, Bool -> Str
text_of = |raw, preserve| decode_xstring(if (preserve) raw else trim_xml_space(raw))

t_text : WorksheetNode -> Str
t_text = |t| match t {
	Branch(head, _) | Leaf(head, _) => text_of(node_text(t), preserves_space(expanded_attributes(head.attributes), Bool.False))
	Text(_) => ""
}

rich_text : List(WorksheetNode) -> Str
rich_text = |children| {
	match children {
		[Leaf(head, text)] if head.kind == TextNode => return text_of(text, preserves_space(expanded_attributes(head.attributes), Bool.False))
		[node] if node_kind(node) == TextNode => return t_text(node)
		_ => {}
	}
	var $text = ""
	for child in children {
		if node_kind(child) == TextNode {
			$text = $text.concat(t_text(child))
		} else {
			match child {
				Branch(head, run) if head.kind == RunNode => {
					for run_child in run {
						if node_kind(run_child) == TextNode {
							$text = $text.concat(t_text(run_child))
						}
					}
				}
				_ => {}
			}
		}
	}
	$text
}

# Shared strings need only their direct text and rich-text runs. Consume source
# events to avoid building a temporary XML tree for each table entry.
# The current depth also tracks ignored subtrees, so only the direct
# si/t and si/r/t paths contribute text.
SharedStringState : {
	depth : U64,
	scope : [OutsideItem, InItem, InRun],
	text_depth : U8,
	text : Str,
	preserve : Bool,
	has_value : Bool,
	wrong_root : Bool,
	strings : List(Str),
}

# A small root preview can reserve shared-string slots without adding state
# to the source-event fold. The full fold still validates and counts every item.
shared_string_capacity : Str, Xml.ReaderProps, U64 -> U64
shared_string_capacity = |text, props, reserve_max| {
	if reserve_max < 1_024 {
		return 0
	}
	prefix = Str.from_utf8_lossy(text.to_utf8().take_first(4_096))
	reader = Xml.Namespaced.reader(prefix, props) ?? return 0
	match reader.next() {
		Event(Start(tag), _) if is_sheet_name(tag.name, "sst") => {
			count = attribute(tag.attributes, "uniqueCount").map_ok(|raw| xml_u32_index(raw) ?? 0) ?? 0
			capacity = count.to_u64().min(reserve_max)
			if (capacity >= 1_024) capacity else 0
		}
		_ => 0
	}
}

read_shared_strings : Part, Xlsx.Limits -> Try(List(Str), Failure)
read_shared_strings = |part, limits| {
	props : Xml.ReaderProps
	props = { max_depth: limits.max_xml_depth, max_elements: limits.max_xml_elements, max_attributes: limits.max_xml_attributes }
	reserve_max = (part.text.count_utf8_bytes() // 32).min(limits.max_xml_elements).min(262_144)
	capacity = shared_string_capacity(part.text, props, reserve_max)
	strings = if (capacity == 0) [] else List.with_capacity(capacity)
	initial : SharedStringState
	initial = { depth: 0, scope: OutsideItem, text_depth: 0, text: "", preserve: Bool.False, has_value: Bool.False, wrong_root: Bool.False, strings }
	read = Xml.Namespaced.fold_source(part.text, props, initial, read_shared_event) ? |error| xml_failure(part.path, error)
	if read.wrong_root {
		Err(UnexpectedRoot({ part: part.path, expected: "sst" }))
	} else {
		Ok(read.strings)
	}
}

read_shared_event : SharedStringState, Xml.Namespaced.SourceEvent -> SharedStringState
read_shared_event = |state, event| {
	if state.wrong_root {
		return state
	}
	match event {
		Start(tag) => {
			if state.depth == 0 {
				{ ..state, depth: if (tag.empty) 0 else 1, wrong_root: !is_sheet_name(tag.name, "sst") }
			} else if tag.empty {
				if state.depth == 1 and is_sheet_name(tag.name, "si") {
					{ ..state, strings: state.strings.append("") }
				} else {
					state
				}
			} else {
				child = { ..state, depth: state.depth + 1 }
				if state.depth == 1 and is_sheet_name(tag.name, "si") {
					{ ..child, scope: InItem }
				} else if state.scope == InItem and state.depth == 2 and is_sheet_name(tag.name, "r") {
					{ ..child, scope: InRun }
				} else if ((state.scope == InItem and state.depth == 2) or (state.scope == InRun and state.depth == 3)) and is_sheet_name(tag.name, "t") {
					# A shared string text element is either si/t or si/r/t.
					preserve = tag.attributes.any(|item| item.name.local == "space" and item.name.namespace == Uri(xml_space_ns) and item.value == "preserve")
					{ ..child, text_depth: child.depth.to_u8_wrap(), preserve }
				} else {
					child
				}
			}
		}
		End(_) => {
			depth = state.depth - 1
			if state.text_depth.to_u64() == state.depth {
				decoded = text_of(state.text, state.preserve)
				# After the first text element, the last string holds the current item.
				strings = if state.has_value {
					state.strings.update(state.strings.len() - 1, |value| append_text(value, decoded)) ?? crash "roc-xlsx bug: a shared-string item has no accumulated value"
				} else {
					state.strings.append(decoded)
				}
				{ ..state, depth, text_depth: 0, text: "", has_value: Bool.True, strings }
			} else if state.scope == InRun and state.depth == 3 {
				{ ..state, depth, scope: InItem }
			} else if state.scope == InItem and state.depth == 2 {
				strings = if (state.has_value) state.strings else state.strings.append("")
				{ ..state, depth, scope: OutsideItem, has_value: Bool.False, strings }
			} else {
				{ ..state, depth }
			}
		}
		Text(fragment) | CData(fragment) if state.text_depth.to_u64() == state.depth =>
			{ ..state, text: append_text(state.text, fragment.value) }
		_ => state
	}
}

append_text : Str, Str -> Str
append_text = |prefix, text|
	if prefix.is_empty() {
		text
	} else {
		prefix.concat(text)
	}

xstring_marker : Parser.Utf8.ByteClass
xstring_marker = Parser.Utf8.ByteClass.from_bytes(['_'])

# ST_Xstring decoding takes one pass, so an escaped underscore does not
# introduce another escape. A UTF-16 surrogate pair is decoded as one scalar.
decode_xstring : Str -> Str
decode_xstring = |text| {
	if !text.contains("_x") {
		return text
	}
	input = text.to_utf8()
	len = input.len()
	var $output = List.with_capacity(len)
	var $index = 0.U64
	while $index < len {
		match escaped_code(input, $index) {
			Ok(high) if is_high_surrogate(high) => {
				match escaped_code(input, $index + 7) {
					Ok(low) if is_low_surrogate(low) => {
						$output = append_code($output, surrogate_scalar(high, low))
						$index = $index + 14
					}
					_ => {
						$output = $output.append('_')
						$index = $index + 1
					}
				}
			}
			Ok(code) if !is_low_surrogate(code) => {
				$output = append_code($output, code)
				$index = $index + 7
			}
			_ if len - $index >= 64 and input.get($index) != Ok('_') => {
				# Copy unescaped bytes in one run, keeping short tails scalar.
				end = Parser.Utf8.find_any(input, $index, xstring_marker)
				$output = $output.append_sublist(input, { start: $index, len: end - $index })
				$index = end
			}
			_ => {
				$output = $output.append(input.get($index) ?? 0)
				$index = $index + 1
			}
		}
	}
	Str.from_utf8_lossy($output)
}

expect {
	plain = Str.join_with(List.repeat("Résumé_😀", 8), " ")
	encoded = "${plain}_x0010_${plain}_xD83D__xDE00_${plain}_x005F_x0041__xDE00_"
	decode_xstring(encoded) == "${plain}\u(10)${plain}😀${plain}_x0041__xDE00_"
}

escaped_code : List(U8), U64 -> Try(U32, [NoEscape])
escaped_code = |bytes, start| {
	if bytes.get(start) != Ok('_') or bytes.get(start + 1) != Ok('x') or bytes.get(start + 6) != Ok('_') {
		return Err(NoEscape)
	}
	a = hex_value(bytes.get(start + 2) ?? 0)?
	b = hex_value(bytes.get(start + 3) ?? 0)?
	c = hex_value(bytes.get(start + 4) ?? 0)?
	d = hex_value(bytes.get(start + 5) ?? 0)?
	Ok(a * 4096 + b * 256 + c * 16 + d)
}

hex_value : U8 -> Try(U32, [NoEscape])
hex_value = |byte|
	if byte >= '0' and byte <= '9' {
		Ok((byte - '0').to_u32())
	} else if byte >= 'A' and byte <= 'F' {
		Ok((byte - 'A').to_u32() + 10)
	} else if byte >= 'a' and byte <= 'f' {
		Ok((byte - 'a').to_u32() + 10)
	} else {
		Err(NoEscape)
	}

is_high_surrogate : U32 -> Bool
is_high_surrogate = |unit| unit >= 0xD800 and unit <= 0xDBFF

is_low_surrogate : U32 -> Bool
is_low_surrogate = |unit| unit >= 0xDC00 and unit <= 0xDFFF

surrogate_scalar : U32, U32 -> U32
surrogate_scalar = |high, low| 0x10000 + (high - 0xD800) * 1024 + (low - 0xDC00)

append_code : List(U8), U32 -> List(U8)
append_code = |bytes, cp| {
	emit = |out, digit| List.append(out, digit.to_u8_wrap())
	tail = |out, digit| List.append(out, (0x80 + digit % 64).to_u8_wrap())
	if cp < 0x80 {
		emit(bytes, cp)
	} else if cp < 0x800 {
		tail(emit(bytes, 0xC0 + cp // 64), cp)
	} else if cp < 0x10000 {
		tail(tail(emit(bytes, 0xE0 + cp // 4096), cp // 64), cp)
	} else {
		tail(tail(tail(emit(bytes, 0xF0 + cp // 262144), cp // 4096), cp // 64), cp)
	}
}

test_sheet : Str -> Try(List(Xlsx.Row), Xlsx.RowsError)
test_sheet = |body| test_sheet_with(body, {})

test_sheet_with : Str, Xlsx.Limits -> Try(List(Xlsx.Row), Xlsx.RowsError)
test_sheet_with = |body, limits| test_worksheet("<s:sheetData>${body}</s:sheetData>", limits)

test_worksheet : Str, Xlsx.Limits -> Try(List(Xlsx.Row), Xlsx.RowsError)
test_worksheet = |body, limits|
	match test_workbook(body, limits) {
		Ok(workbook) =>
			match workbook.sheet("Data") {
				Ok(sheet) => sheet.read_rows()
				Err(_) => crash "the test workbook has no Data sheet"
			}
		Err(_) => crash "the test workbook does not open"
	}

test_workbook : Str, Xlsx.Limits -> Try(Xlsx.Workbook, Xlsx.OpenError)
test_workbook = |body, limits| {
	office = office_rel_ns
	relationships = relationships_ns
	namespace = sheet_ns
	parts = [
		{ path: "[Content_Types].xml", content: "<Types xmlns='http://schemas.openxmlformats.org/package/2006/content-types'/>".to_utf8() },
		{ path: "_rels/.rels", content: "<Relationships xmlns='${relationships}'><Relationship Id='r1' Type='${office}/officeDocument' Target='/custom/book.xml'/></Relationships>".to_utf8() },
		{ path: "custom/book.xml", content: "<workbook xmlns='${namespace}' xmlns:rel='${office}'><sheets><sheet name='Data' rel:id='r2'/></sheets></workbook>".to_utf8() },
		{ path: "custom/_rels/book.xml.rels", content: "<Relationships xmlns='${relationships}'><Relationship Id='r2' Type='${office}/worksheet' Target='../separate/./data.xml'/></Relationships>".to_utf8() },
		{ path: "separate/data.xml", content: "<s:worksheet xmlns:s='${namespace}'>${body}</s:worksheet>".to_utf8() },
	]
	Xlsx.open(Archive.create(parts), limits)
}

## Sparse references, typed values, formula caches and rich text are read in file order.
expect {
	rows = test_sheet("<s:row r='3'><s:c r='B3' t='b'><s:v>1</s:v></s:c><s:c><s:f t='array' ref='C3'>SUM(1,2)</s:f><s:v>3.0</s:v></s:c></s:row><s:row><s:c t='inlineStr' s='0'><s:is><s:r><s:t xml:space='preserve'> a_x000D_</s:t></s:r><s:rPh sb='0' eb='1'><s:t>ignored</s:t></s:rPh><s:r><s:t>_xD83D__xDE00__x005F_x0042_</s:t></s:r></s:is></s:c></s:row>")?
	rows == [
		{
			number: 3,
			cells: [
				{ column: 2, style: { xf: 0, format: Code("General") }, value: Boolean(Bool.True), formula: Constant },
				{ column: 3, style: { xf: 0, format: Code("General") }, value: Number(Xlsx.Number.("3.0")), formula: ArrayFormula({ text: "SUM(1,2)", range: "C3" }) },
			],
		},
		{ number: 4, cells: [{ column: 1, style: { xf: 0, format: Code("General") }, value: Text(" a\r😀_x0042_"), formula: Constant }] },
	]
}

## Numbers keep their spelling and convert exactly to Dec where Dec can hold them.
expect {
	rows = test_sheet("<s:row><s:c><s:v>0.1</s:v></s:c><s:c><s:v>1e25</s:v></s:c><s:c><s:v>1.0</s:v></s:c><s:c><s:v>1</s:v></s:c></s:row>")?
	numbers = rows.first()?.cells.map(
		|cell|
			match cell.value {
				Number(number) => Ok(number)
				_ => Err(NotANumber)
			},
	)
	match numbers {
		[Ok(tenth), Ok(huge), Ok(one), Ok(also_one)] =>
			tenth.to_dec() == Ok(0.1) and huge.to_dec() == Err(Unrepresentable) and huge.to_f64() == 1e25 and one == also_one and one.to_str() == "1.0"
		_ => Bool.False
	}
}

## Numeric caches trim only XML whitespace and preserve the exact remaining spelling.
expect {
	rows = test_sheet("<s:row><s:c/><s:c><s:v> &#9;&#10;&#13;</s:v></s:c><s:c><s:v>  +001.00e-2&#9;</s:v></s:c><s:c><s:f>1-1</s:f><s:v>-0</s:v></s:c></s:row>")?
	rows.first()?.cells.map(|cell| (cell.value, cell.formula))
		== [(Blank, Constant), (Blank, Constant), (Number(Xlsx.Number.("+001.00e-2")), Constant), (Number(Xlsx.Number.("-0")), Formula("1-1"))]
}

## Nondecimal, malformed, or overflowing caches retain the same value error.
expect [" 0x10 ", "1_0", "NaN", " 1e999 ", "1 2", "+", ".", "\u(00A0)1"].all(
	|raw| test_sheet("<s:row><s:c><s:v>${raw}</s:v></s:c></s:row>") == Err(InvalidCell({ part: "separate/data.xml", reference: "A1", reason: Value })),
)

## Date style still determines the result independently of the number's spelling.
expect {
	rows = test_styled("", "<xf numFmtId='14'/>", "<row><c><v>  002.50 </v></c></row>", Date1904)?
	match rows.first()?.cells.first()?.value {
		DateTime(date) => date.system() == Date1904 and date.serial().to_str() == "002.50"
		_ => Bool.False
	}
}

## A date cell's text is an ISO 8601 date.
expect test_sheet("<s:row><s:c t='d'><s:v>3 Feb 2025</s:v></s:c></s:row>") == Err(InvalidCell({ part: "separate/data.xml", reference: "A1", reason: Value }))

## Error values are tags, with unfamiliar codes kept as spelled.
expect {
	codes = ["#NULL!", "#DIV/0!", "#VALUE!", "#REF!", "#NAME?", "#NUM!", "#N/A", "#SPILL!"]
	cells = Str.join_with(codes.map(|code| "<s:c t='e'><s:v>${code}</s:v></s:c>"), "")
	rows = test_sheet("<s:row>${cells}<s:c t='d'><s:v>2025-02-03</s:v></s:c></s:row>")?
	rows.first()?.cells.map(|cell| cell.value) == [Error(Null), Error(DivZero), Error(BadValue), Error(BadRef), Error(BadName), Error(BadNum), Error(NotAvailable), Error(Other("#SPILL!")), IsoDate("2025-02-03")]
}

## Each formula type of the file format has its own tag.
expect {
	rows = test_sheet("<s:row><s:c><s:f t='shared' ref='A1:A2' si=' 0 '>B1</s:f></s:c><s:c><s:f t='shared' si=' 0 '/></s:c><s:c><s:f ca='1' t='normal'>NOW()</s:f></s:c><s:c><s:f t='dataTable' ref='D1:E2' r1='A9'/></s:c><s:c><s:f t='dataTable' ref='D1:E2' dtr='1' r1='A9'/></s:c><s:c><s:f t='dataTable' ref='D1:E2' dt2D='true' r1='A9' r2='B9'/></s:c><s:c><s:f t='dataTable' ref='D1:E2' dt2D='1' r1='A9' r2='B9' del2='true'/></s:c><s:c><s:f t='dataTable' ref='D1:E2' r1='A9' del1='1'/></s:c></s:row>")?
	rows.first()?.cells.map(|cell| cell.formula) == [
		SharedFormula({ group: 0, role: Source({ text: "B1", range: "A1:A2" }) }),
		SharedFormula({ group: 0, role: Member }),
		Formula("NOW()"),
		DataTableFormula({ range: "D1:E2", input: Column(Cell("A9")) }),
		DataTableFormula({ range: "D1:E2", input: Row(Cell("A9")) }),
		DataTableFormula({ range: "D1:E2", input: RowAndColumn({ row: Cell("A9"), column: Cell("B9") }) }),
		DataTableFormula({ range: "D1:E2", input: RowAndColumn({ row: Cell("A9"), column: Deleted("B9") }) }),
		DataTableFormula({ range: "D1:E2", input: Column(Deleted("A9")) }),
	]
}

## A formula missing what its type requires is a located error.
expect {
	invalid = Err(InvalidCell({ part: "separate/data.xml", reference: "A1", reason: Formula }))
	["<s:f t='shared'/>", "<s:f t='array'>1</s:f>", "<s:f t='array' ref=' A1:A2 '>1</s:f>", "<s:f t=' array ' ref='A1'>1</s:f>", "<s:f t='dataTable' ref='A1:A2' r1='B1 '/>", "<s:f t='dataTable' ref='A1'/>", "<s:f t='dataTable' ref='A1' r1='B1' dt2D='1'/>", "<s:f t='dataTable' ref='A1' r1='B1' dtr='yes'/>", "<s:f t='other'/>"]
		.all(|body| test_sheet("<s:row><s:c>${body}</s:c></s:row>") == invalid)
}

## Cell references name a row and a column.
expect Xlsx.cell_reference({ row: 7, column: 2 }) == "B7" and Xlsx.cell_reference({ row: 1_048_576, column: 16_384 }) == "XFD1048576"

## Narrow rows can reuse canonical authored digits and still accept other
## valid row spellings, implicit row numbers, and padded A1 references.
expect {
	cells = |address| "<s:c r='${address}'/><s:c/><s:c/><s:c/>"
	rows = test_sheet("<s:row r='10'>${cells("C0010")}</s:row><s:row r='  +00011  '>${cells("C11")}</s:row><s:row r='0012'>${cells("C0012")}</s:row><s:row>${cells("C13")}</s:row><s:row r='1048576'>${cells("XFA1048576")}</s:row>")?
	rows.map(|row| (row.number, row.cells.map(|cell| cell.column)))
		== [(10, [3, 4, 5, 6]), (11, [3, 4, 5, 6]), (12, [3, 4, 5, 6]), (13, [3, 4, 5, 6]), (1_048_576, [16_381, 16_382, 16_383, 16_384])]
}

## XML row-index permission for a leading plus cannot leak into cell
## syntax. Wrong-row references take priority over cell order.
expect {
	invalid = |address| Err(InvalidCell({ part: "separate/data.xml", reference: address, reason: Reference }))
	test_sheet("<s:row r='+10'><s:c r='A+10'/><s:c/><s:c/><s:c/></s:row>") == invalid("A+10")
		and test_sheet("<s:row r='10'><s:c r='B10'/><s:c r='A9'/><s:c/><s:c/></s:row>") == invalid("A9")
		and test_sheet("<s:row r='10'><s:c r='B10'/><s:c r='A10'/><s:c/><s:c/></s:row>")
			== Err(InvalidCell({ part: "separate/data.xml", reference: "A10", reason: Order }))
		and test_sheet("<s:row r='1 0'><s:c r='a1'/><s:c/><s:c/><s:c/></s:row>")
			== Err(InvalidRow({ part: "separate/data.xml", number: "1 0", reason: Number }))
}

## An implicit column after XFD is located by the reference it would have had.
expect test_sheet("<s:row r='7'><s:c r='XFD7'/><s:c/></s:row>") == Err(InvalidCell({ part: "separate/data.xml", reference: "XFE7", reason: Reference }))

## An implicit row after the last is located by the number it would have had.
expect test_sheet("<s:row r='1048576'/><s:row/>") == Err(InvalidRow({ part: "separate/data.xml", number: "1048577", reason: Number }))

## Rows are in increasing order, and so are the cells of a row.
expect {
	part = "separate/data.xml"
	test_sheet("<s:row/><s:row r='1'/>") == Err(InvalidRow({ part, number: "1", reason: Order }))
		and test_sheet("<s:row r='3'/><s:row r='2'/>") == Err(InvalidRow({ part, number: "2", reason: Order }))
		and test_sheet("<s:row><s:c r='B1'/><s:c r='A1'/></s:row>") == Err(InvalidCell({ part, reference: "A1", reason: Order }))
		and test_sheet("<s:row><s:c/><s:c r='A1'/></s:row>") == Err(InvalidCell({ part, reference: "A1", reason: Order }))
		and test_sheet("<s:row r='2'/><s:row><s:c r='C3'/><s:c/></s:row>").is_ok()
}

# A package whose workbook part lists the given sheets, each a worksheet.
test_open : Str, Str -> Try(Xlsx.Workbook, Xlsx.OpenError)
test_open = |sheets, relationships| {
	office = office_rel_ns
	namespace = sheet_ns
	parts = [
		{ path: "[Content_Types].xml", content: "<Types xmlns='http://schemas.openxmlformats.org/package/2006/content-types'/>".to_utf8() },
		{ path: "_rels/.rels", content: "<Relationships xmlns='${relationships_ns}'><Relationship Id='r1' Type='${office}/officeDocument' Target='book.xml'/></Relationships>".to_utf8() },
		{ path: "book.xml", content: "<workbook xmlns='${namespace}' xmlns:r='${office}'><sheets>${sheets}</sheets></workbook>".to_utf8() },
		{ path: "_rels/book.xml.rels", content: "<Relationships xmlns='${relationships_ns}'>${relationships}<Relationship Id='s' Type='${office}/worksheet' Target='s.xml'/></Relationships>".to_utf8() },
		{ path: "s.xml", content: "<worksheet xmlns='${namespace}'><sheetData/></worksheet>".to_utf8() },
	]
	Xlsx.open(Archive.create(parts), {})
}

## Case-insensitive hits and authored miss spellings across the index threshold.
expect [1.U64, 10, 63, 64].all(
	|count| {
		sheets = List.repeat({}, count).map_with_index(|_, at| "<sheet name='Tab${(at + 1).to_str()}' r:id='s'/>")
		match test_open(Str.join_with(sheets, ""), "") {
			Ok(workbook) =>
				workbook.sheets().len() == count
					and workbook.sheet("tAB${count.to_str()}").map_ok(|sheet| sheet.name()) == Ok("Tab${count.to_str()}")
					and workbook.sheet("Not A Tab").map_ok(|_| {}) == Err(SheetNotFound("Not A Tab"))
			Err(_) => Bool.False
		}
	},
)

## Large workbooks resolve worksheet names with the same ASCII folding and
## order as small workbooks. Other tabs reserve names without being listed.
expect {
	sheets = List.repeat({}, 63).map_with_index(|_, at| "<sheet name='Tab${(at + 1).to_str()}' r:id='s'/>")
	chart = "<sheet name='Chart' r:id='chart'/>"
	module_tab = "<sheet name='ÄModule' state='hidden' r:id=''/>"
	rels = "<Relationship Id='chart' Type='${office_rel_ns}/chartsheet' Target='chart.xml'/>"
	listed = Str.join_with(sheets.take_first(1).concat([chart]).concat(sheets.drop_first(1)), "")
	# The chartsheet is skipped even between indexed worksheets.
	workbook = test_open(listed.concat(module_tab), rels)?
	opened = workbook.sheet("TAB63")?
	hidden = workbook.sheet("ÄMODULE")?
	workbook.sheets().len() == 64
		and opened.name() == "Tab63"
		and hidden.name() == "ÄModule"
		and hidden.visibility() == Hidden
		and hidden.read_rows() == Ok([])
		and workbook.sheet("ämodule").map_ok(|_| {}) == Err(SheetNotFound("ämodule"))
		and workbook.sheet("CHART").map_ok(|_| {}) == Err(SheetNotFound("CHART"))
		and test_open(listed.concat("<sheet name='tAb63' r:id='s'/>"), rels).map_ok(|_| {}) == Err(InvalidSheet({ part: "book.xml", problem: DuplicateName("tAb63") }))
}

## Malformed sheet and relationship records name what is missing or wrong.
expect {
	opened = |sheets, relationships| test_open(sheets, relationships).map_ok(|_| {})
	invalid_sheet = |problem| Err(InvalidSheet({ part: "book.xml", problem }))
	invalid_rel = |problem| Err(InvalidRelationship({ part: "_rels/book.xml.rels", problem }))
	opened("<sheet r:id='s'/>", "") == invalid_sheet(MissingName)
		and opened("<sheet name='A_x0042_'/>", "") == invalid_sheet(MissingRelationshipId("AB"))
		and opened("<sheet name='A' state='gone' r:id='s'/>", "") == invalid_sheet(InvalidState({ name: "A", state: "gone" }))
		and opened("", "<Relationship Type='t' Target='x'/>") == invalid_rel(MissingId)
		and opened("", "<Relationship Id='x' Target='x'/>") == invalid_rel(MissingType("x"))
		and opened("", "<Relationship Id='x' Type='t'/>") == invalid_rel(MissingTarget("x"))
		and opened("<sheet name='A' r:id='s'/><sheet name='a' r:id='s'/>", "") == invalid_sheet(DuplicateName("a"))
		and opened("<sheet name='A' r:id='s'/>", "") == Ok({})
}

## Relationship validation keeps required-attribute and duplicate errors in order.
expect {
	opened = |sheets, relationships| test_open(sheets, relationships).map_ok(|_| {})
	part = "_rels/book.xml.rels"
	valid = "<Relationship Target='x' Type='t' Id='x'/>"
	styles = "<Relationship Id='a' Type='${strict_office_rel_ns}/styles' Target='a.xml'/><Relationship Id='b' Type='${office_rel_ns}/styles' Target='b.xml'/>"
	opened("", valid) == Ok({})
		and opened("", "${valid}${valid}") == Err(DuplicateRelationship({ part, id: "x" }))
		and opened("", "${valid}<Relationship Id='x' Target='x'/>") == Err(InvalidRelationship({ part, problem: MissingType("x") }))
		and opened("", "<Relationship xmlns:e='urn:extra' e:Id='x' Type='t' Target='x'/>") == Err(InvalidRelationship({ part, problem: MissingId }))
		and opened("", styles) == Err(DuplicateRelationshipType({ part, kind: "styles" }))
		and opened("<sheet r:id='s'/>", styles) == Err(InvalidSheet({ part: "book.xml", problem: MissingName }))
}

## Package and XML limits are reported against the limit and where they were exceeded.
expect {
	bytes = Xlsx.create([{ name: "Sheet1", rows: [[Text("A")]] }]) ?? []
	Xlsx.open(bytes, { max_entries: 4 }).map_ok(|_| {}) == Err(LimitExceeded({ limit: MaxEntries, max: 4, at: Package }))
		and Xlsx.open(bytes, { max_xml_depth: 1 }).map_ok(|_| {}) == Err(LimitExceeded({ limit: MaxXmlDepth, max: 1, at: Part("_rels/.rels") }))
		and Xlsx.open([], {}).map_ok(|_| {}) == Err(InvalidArchive(NotZip))
}

# A workbook with a stylesheet, its own number formats, and one sheet.
test_styled : Str, Str, Str, [Date1900, Date1904] -> Try(List(Xlsx.Row), [Opened(Xlsx.OpenError), Rows(Xlsx.RowsError)])
test_styled = |formats, xfs, rows, system| {
	office = office_rel_ns
	namespace = sheet_ns
	properties = match system {
		Date1900 => ""
		Date1904 => "<workbookPr date1904='true'/>"
	}
	parts = [
		{ path: "[Content_Types].xml", content: "<Types xmlns='http://schemas.openxmlformats.org/package/2006/content-types'/>".to_utf8() },
		{ path: "_rels/.rels", content: "<Relationships xmlns='${relationships_ns}'><Relationship Id='r1' Type='${office}/officeDocument' Target='book.xml'/></Relationships>".to_utf8() },
		{ path: "book.xml", content: "<workbook xmlns='${namespace}' xmlns:r='${office}'>${properties}<sheets><sheet name='S' r:id='s'/></sheets></workbook>".to_utf8() },
		{ path: "_rels/book.xml.rels", content: "<Relationships xmlns='${relationships_ns}'><Relationship Id='s' Type='${office}/worksheet' Target='s.xml'/><Relationship Id='t' Type='${office}/styles' Target='styles.xml'/></Relationships>".to_utf8() },
		{ path: "styles.xml", content: "<styleSheet xmlns='${namespace}'><numFmts>${formats}</numFmts><cellXfs>${xfs}</cellXfs></styleSheet>".to_utf8() },
		{ path: "s.xml", content: "<worksheet xmlns='${namespace}'><sheetData>${rows}</sheetData></worksheet>".to_utf8() },
	]
	workbook = Xlsx.open(Archive.create(parts), {}) ? Opened
	sheet = workbook.sheet("S") ? |_| Opened(MissingWorkbook)
	sheet.read_rows().map_err(|error| Rows(error))
}

## A date or time format makes a number a DateTime; its style resolves the format.
expect {
	formats = "<numFmt numFmtId='164' formatCode='yyyy-mm-dd'/><numFmt numFmtId='165' formatCode='[h]:mm'/><numFmt numFmtId='4' formatCode='dd/mm'/>"
	xfs = "<xf/><xf numFmtId='164'/><xf numFmtId='165'/><xf numFmtId='4'/><xf numFmtId='14'/><xf numFmtId='5'/><xf numFmtId='46'/>"
	rows = test_styled(formats, xfs, "<row><c><v>1</v></c><c s='1'><v>45000.5</v></c><c s='2'><v>1.5</v></c><c s='3'><v>2</v></c><c s='4' t='s'/><c s='5'><v>3</v></c><c s='6'><v>4</v></c></row>", Date1904)?
	cells = rows.first()?.cells
	kinds = cells.map(
		|cell|
			match cell.value {
				DateTime(date_time) => if (date_time.system() == Date1904) "date" else "date1900"
				Number(_) => "number"
				Blank => "blank"
				_ => "other"
			},
	)
	kinds == ["number", "date", "number", "date", "blank", "number", "number"]
		and cells.map(|cell| cell.style.number_format()) == [Code("General"), Code("yyyy-mm-dd"), Code("[h]:mm"), Code("dd/mm"), Code("mm-dd-yy"), Builtin(5), Code("[h]:mm:ss")]
		and cells.map(|cell| cell.style.xf_index()) == [0, 1, 2, 3, 4, 5, 6]
}

## A style index names one of the stylesheet's cell formats, or the default without one.
expect {
	invalid = Err(Rows(InvalidCell({ part: "s.xml", reference: "A1", reason: Style })))
	test_styled("", "<xf/>", "<row><c s='1'/></row>", Date1900) == invalid
		and test_sheet("<s:row><s:c s='1'/></s:row>") == Err(InvalidCell({ part: "separate/data.xml", reference: "A1", reason: Style }))
		and test_styled("<numFmt formatCode='0'/>", "<xf/>", "", Date1900) == Err(Opened(InvalidStylesheet({ part: "styles.xml", problem: MissingNumberFormatId })))
}

## Date and time tokens count only outside quotes, escapes and brackets, in the first section.
expect {
	dates = ["yyyy-mm-dd", "d-mmm", "h:mm AM/PM", "[$-409]mmmm d, yyyy", "[Red]hh:mm", "\\d yyyy", "mm:ss.0", "A/P h", "a/P", "d[hM]", "General;yyyy"]
	numbers = ["General", "0.00E+00", "0.00\" days\"", "[$€-407]#,##0.00", "[h]:mm:ss", "[MM]:ss", "[hhh]:mm", "0;yyyy", "a/", "d[hH]", "_m0*h", "0\\d\\a\\y\\s", "@"]
	dates.all(|code| is_date_code(code) or code == "General;yyyy") and numbers.all(|code| !is_date_code(code)) and !is_date_code("General;yyyy")
}

## The first section ends at a semicolon outside quotes, escapes and brackets.
expect {
	dates = ["0\\;yyyy", "0_;yyyy", "0*;yyyy", "[;]yyyy", "\";\"yyyy"]
	numbers = ["0;\\yyyy", "\"x\";yyyy", "[hhh]:mm", "[SS].0", "ggg e", "bbbb"]
	dates.all(is_date_code) and numbers.all(|code| !is_date_code(code))
}

## An empty cellXfs leaves the default format; a repeated custom id's last code stands.
expect {
	formats = "<numFmt numFmtId='164' formatCode='0.0'/><numFmt numFmtId='164' formatCode='yyyy_x002D_mm'/>"
	dated = test_styled(formats, "<xf/><xf numFmtId='164'/><xf numFmtId='164'/>", "<row><c s='1'><v>1</v></c><c s='2'><v>2</v></c></row>", Date1900)?
	empty = test_styled("", "", "<row><c s='0'><v>1</v></c></row>", Date1900)?
	cells = dated.first()?.cells
	cells.map(|cell| cell.style.number_format()) == [Code("yyyy-mm"), Code("yyyy-mm")]
		and cells.all(
			|cell| match cell.value {
				DateTime(_) => Bool.True
				_ => Bool.False
			},
		)
		and empty.first()?.cells.map(|cell| cell.style.number_format()) == [Code("General")]
}

## Serials count days from the system's epoch, with 1900-02-29 as day 60.
expect {
	at = |serial, system|
		match serial_parts(serial, system) {
			Ok(p) => Ok([p.year.to_u64(), p.month.to_u64(), p.day.to_u64(), p.hour.to_u64(), p.minute.to_u64(), p.second.to_u64(), p.millisecond.to_u64()])
			Err(_) => Err(OutOfRange)
		}
	at(0, Date1900) == Ok([1900, 1, 0, 0, 0, 0, 0])
		and at(0.5, Date1900) == Ok([1900, 1, 0, 12, 0, 0, 0])
		and at(1, Date1900) == Ok([1900, 1, 1, 0, 0, 0, 0])
		and at(59, Date1900) == Ok([1900, 2, 28, 0, 0, 0, 0])
		and at(60, Date1900) == Ok([1900, 2, 29, 0, 0, 0, 0])
		and at(61, Date1900) == Ok([1900, 3, 1, 0, 0, 0, 0])
		and at(45000.9999999999, Date1900) == Ok([2023, 3, 16, 0, 0, 0, 0])
		and at(2958465.99999999, Date1900) == Ok([9999, 12, 31, 23, 59, 59, 999])
		and at(2958466, Date1900) == Err(OutOfRange)
		and at(2958465.9999999995, Date1900) == Err(OutOfRange)
		and at(-1, Date1900) == Err(OutOfRange)
		and at(0, Date1904) == Ok([1904, 1, 1, 0, 0, 0, 0])
		and at(40000, Date1904) == Ok([2013, 7, 7, 0, 0, 0, 0])
		and at(2957003.5, Date1904) == Ok([9999, 12, 31, 12, 0, 0, 0])
		and at(2957004, Date1904) == Err(OutOfRange)
}

## A date and time converts to a serial and back, and instants compare across systems.
expect {
	samples : List(Xlsx.DateParts)
	samples = [{ year: 1900, month: 1, day: 0 }, { year: 1900, month: 2, day: 28 }, { year: 1900, month: 2, day: 29 }, { year: 1900, month: 3, day: 1, hour: 6 }, { year: 2024, month: 2, day: 29, hour: 23, minute: 59, second: 59, millisecond: 999 }, { year: 9999, month: 12, day: 31 }]
	round_trips = samples.all(
		|calendar|
			match Xlsx.DateTime.from_parts(calendar) {
				Ok(date_time) => date_time.parts() == Ok(calendar)
				Err(_) => Bool.False
			},
	)
	invalid : List(Xlsx.DateParts)
	invalid = [{ year: 1899, month: 12, day: 31 }, { year: 1901, month: 2, day: 29 }, { year: 2024, month: 13, day: 1 }, { year: 2024, month: 1, day: 1, hour: 24 }, { year: 10000, month: 1, day: 1 }]
	in_1904 = { serial: Xlsx.Number.("0"), system: Date1904 }
	round_trips
		and invalid.all(|calendar| Xlsx.DateTime.from_parts(calendar).map_ok(|_| {}) == Err(OutOfRange))
		and Xlsx.DateTime.from_parts({ year: 1904, month: 1, day: 1 }) == Ok(in_1904)
		and Xlsx.DateTime.from_parts({ year: 2000, month: 1, day: 1, hour: 12 }).map_ok(|date_time| date_time.serial().to_str()) == Ok("36526.5")
}

## Numbers are built from Dec, F64, literals or a worksheet spelling, always finite.
expect {
	literal : Xlsx.Number
	literal = 95
	Xlsx.Number.from_dec(0.1).to_str() == "0.1"
		and literal.to_str() == "95.0"
		and Xlsx.Number.from_f64(1e25).map_ok(Xlsx.Number.to_str) == Ok("1e25")
		and Xlsx.Number.from_f64(F64.nan).map_ok(|_| {}) == Err(NotFinite)
		and Xlsx.Number.from_str("-6.25E+3").map_ok(Xlsx.Number.to_dec) == Ok(Ok(-6250))
		and ["", "0x10", "1_0", "NaN", "1e999", " 1"].all(|text| Xlsx.Number.from_str(text).map_ok(|_| {}) == Err(InvalidNumber))
}

## Text keeps its leading and trailing whitespace only with xml:space="preserve", as Excel reads it.
expect {
	rows = test_sheet("<s:row><s:c t='inlineStr'><s:is><s:t>\n a b\t</s:t></s:is></s:c><s:c t='inlineStr'><s:is><s:t xml:space='preserve'> a </s:t></s:is></s:c><s:c t='inlineStr'><s:is><s:r><s:t>East</s:t></s:r><s:r><s:t> &amp; West</s:t></s:r></s:is></s:c><s:c t='inlineStr'><s:is><s:t>_x0020_a_x0020_</s:t></s:is></s:c></s:row>")?
	shared = read_shared_strings({ path: "shared.xml", text: "<sst xmlns='${sheet_ns}'><si><t> a </t></si><si><r><t>East</t></r><r><t xml:space='preserve'> &amp; West</t></r></si></sst>" }, {})
	rows.first()?.cells.map(|cell| cell.value) == [Text("a b"), Text(" a "), Text("East& West"), Text(" a ")]
		and shared == Ok(["a", "East & West"])
}

## A reference outside Excel's column bounds returns a located error.
expect test_sheet("<s:row><s:c r='XFE1'/></s:row>") == Err(InvalidCell({ part: "separate/data.xml", reference: "XFE1", reason: Reference }))

## A shared string index outside the table returns a located error.
expect test_sheet("<s:row><s:c t='s'><s:v>42</s:v></s:c></s:row>") == Err(InvalidCell({ part: "separate/data.xml", reference: "A1", reason: SharedStringIndex }))

## Limits reject the worksheet before the parser receives its XML.
expect {
	match test_sheet_with("<s:row/>", { max_worksheet_bytes: 10 }) {
		Err(LimitExceeded({ limit: MaxWorksheetBytes, max: 10, at: Part("separate/data.xml") })) => Bool.True
		_ => Bool.False
	}
}

## A valid first row cannot hide malformed XML later in the same sheet.
expect
	test_sheet("<s:row/><s:row><s:c></s:row>")
		== Err(InvalidXml({ part: "separate/data.xml", line: 1, column: 115, problem: "end tag </s:row> does not match start tag <s:c>" }))

## Rows are read lazily: a loop that stops at the first row never reaches
## malformed XML after it, and a failure is the last item.
expect {
	workbook = test_workbook("<s:sheetData><s:row r='2'/><s:row><s:c></s:row></s:sheetData>", {})?
	sheet = workbook.sheet("Data")?
	var $first = Err(Missing)
	for result in sheet.rows() {
		$first = result.map_err(|_| Failed)
		break
	}
	items = List.from_iter(sheet.rows())
	later = items.get(1)?
	$first.map_ok(|row| row.number) == Ok(2)
		and items.len() == 2
		and later.is_err()
		and sheet.read_rows().map_ok(|_| {}) == later.map_ok(|_| {})
}

## XML can be encoded in UTF-16 in either byte order, including supplementary scalars.
expect {
	xml_text([0xFF, 0xFE, 0xA9, 0x03, 0x3D, 0xD8, 0x80, 0xDE]) == Ok("Ω🚀")
		and xml_text([0xFE, 0xFF, 0x03, 0xA9, 0xD8, 0x3D, 0xDE, 0x80]) == Ok("Ω🚀")
		and xml_text([0xFF, 0xFE, 0x3D, 0xD8]) == Err(InvalidEncoding)
		and xml_text([0xFE, 0xFF, 0xDE, 0x80]) == Err(InvalidEncoding)
}

## UTF-16 transcoding preserves scalars and distinguishes malformed sequences.
expect {
	encode = |units, little| units.fold(
		if (little) [0xFF, 0xFE] else [0xFE, 0xFF],
		|out, unit| {
			low = unit.to_u8_wrap()
			high = (unit / 256).to_u8_wrap()
			if (little) out.append(low).append(high) else out.append(high).append(low)
		},
	)
	valid = [0.U16, 0x7F, 0x80, 0x7FF, 0x800, 0xFEFF, 0xDBFF, 0xDFFF]
	var $success = Bool.True
	var $padding = 0.U64
	while $padding <= 33 {
		ascii = List.repeat(65.U16, $padding)
		units = ascii.concat(valid).concat(ascii)
		text = Str.join_with(List.repeat("A", $padding), "")
		expected = Ok("${text}\u(0)\u(7F)\u(80)\u(7FF)\u(800)\u(FEFF)\u(10FFFF)${text}")
		for little in [Bool.True, Bool.False] {
			$success = $success
				and xml_text(encode(units, little)) == expected
				and xml_text(encode(ascii.append(0xD800), little)) == Err(InvalidEncoding)
				and xml_text(encode(ascii.append(0xD800).append(65), little)) == Err(InvalidEncoding)
				and xml_text(encode(ascii.append(0xDC00), little)) == Err(InvalidEncoding)
				and xml_text(encode(ascii, little).append(0)) == Err(InvalidEncoding)
		}
		$padding = $padding + 1
	}
	$success and xml_text([0xFF, 0xFE]) == Ok("") and xml_text([0xFE, 0xFF]) == Ok("")
}

## XML whitespace in row and style indexes is ignored. Decimal cell spelling is retained.
expect {
	rows = test_sheet("<s:row r='  +2 '><s:c r='A2' s='  0  '><s:v> +.50E+1 </s:v></s:c></s:row>")?
	cell = rows.first()?.cells.first()?
	cell.style.xf_index() == 0 and match cell.value {
		Number(number) => number.to_str() == "+.50E+1" and number.to_dec() == Ok(5) and number.to_f64() == 5
		_ => Bool.False
	}
}

## Missing or empty non-string caches are blank. An explicit empty string cache is text.
expect {
	rows = test_sheet("<s:row><s:c t='b'><s:f>TRUE()</s:f><s:v/></s:c><s:c t='e'><s:v> </s:v></s:c><s:c t='d'/><s:c t='s'><s:v/></s:c><s:c t='str'><s:v/></s:c><s:c t='str'/><s:c t='b'><s:v>0</s:v></s:c></s:row>")?
	row = rows.first()?
	row.cells.map(|cell| cell.value) == [Blank, Blank, Blank, Blank, Text(""), Blank, Boolean(Bool.False)]
		and (row.cells.first()?.formula == Formula("TRUE()"))
}

## Spreadsheet integers and numeric cell values do not accept Roc's literal syntax or non-finite doubles.
expect {
	row_error = Err(InvalidRow({ part: "separate/data.xml", number: "1_000", reason: Number }))
	style_error = Err(InvalidCell({ part: "separate/data.xml", reference: "A1", reason: Style }))
	index_error = Err(InvalidCell({ part: "separate/data.xml", reference: "A1", reason: SharedStringIndex }))
	value_error = Err(InvalidCell({ part: "separate/data.xml", reference: "A1", reason: Value }))
	test_sheet("<s:row r='1_000'/>") == row_error
		and test_sheet("<s:row><s:c s='0x10'/></s:row>") == style_error
		and test_sheet("<s:row><s:c t='s'><s:v>0_0</s:v></s:c></s:row>") == index_error
		and ["1_000", "0x1.0p+0", "NaN", "INF", "1e999", "1e+", "\u(00A0)1"].all(|number| test_sheet("<s:row><s:c><s:v>${number}</s:v></s:c></s:row>") == value_error)
}

## An empty sheetData is a valid grid. A missing or duplicate grid is malformed.
expect {
	test_worksheet("<s:sheetData/>", {}) == Ok([])
		and test_worksheet("<s:row/>", {}) == Err(InvalidContainer({ part: "separate/data.xml", name: "sheetData", reason: Missing }))
		and test_worksheet("<s:sheetData><s:row/></s:sheetData><s:sheetData/>", {}) == Err(InvalidContainer({ part: "separate/data.xml", name: "sheetData", reason: Duplicate }))
}

## Canonical boolean digits and padded boolean strings keep the same values.
expect {
	row = test_sheet("<s:row><s:c t='b'><s:v> 0 </s:v></s:c><s:c t='b'><s:v> 1 </s:v></s:c><s:c t='b'><s:v>false</s:v></s:c><s:c t='b'><s:v> true </s:v></s:c><s:c t='b'/></s:row>")?.first()?
	row.cells.map(|cell| cell.value) == [Boolean(Bool.False), Boolean(Bool.True), Boolean(Bool.False), Boolean(Bool.True), Blank]
		and ["2", "TRUE", "\u(00a0)1"].all(
			|boolean|
				test_sheet("<s:row><s:c t='b'><s:v>${boolean}</s:v></s:c></s:row>")
					== Err(InvalidCell({ part: "separate/data.xml", reference: "A1", reason: Value })),
		)
}

## The shared-string scanner preserves item indices, XML text fragments and rich runs.
expect {
	part = { path: "shared.xml", text: "<m:sst xmlns:m='${sheet_ns}' xmlns:other='urn:other'><m:si/><other:si><m:t>not an item</m:t></other:si><m:si><m:t>a<![CDATA[_x00]]>0D_&amp;b</m:t></m:si><m:si><m:r><m:rPr/><m:t>A</m:t></m:r><m:rPh sb='0' eb='1'><m:t>phonetic</m:t></m:rPh><m:r><m:t>C</m:t></m:r></m:si></m:sst>" }
	read_shared_strings(part, {}) == Ok(["", "a\r&b", "AC"])
}

## The current rich-text item retains its index across empty and ignored runs.
expect {
	text = "<m:sst xmlns:m='${sheet_ns}' xmlns:ext='urn:ext'><m:si/><m:si><m:r><m:t/></m:r><ext:t>skip</ext:t></m:si><m:si><m:t> </m:t><m:r><m:t xml:space='preserve'> East </m:t></m:r><m:r/><m:rPh><m:t>skip</m:t></m:rPh><m:r><m:t>a<ext:child>skip</ext:child><![CDATA[_x00]]>0D_&amp;b</m:t></m:r></m:si><m:si><m:t> next </m:t></m:si><m:si></m:si></m:sst>"
	read_shared_strings({ path: "shared.xml", text }, {}) == Ok(["", "", " East a\r&b", "next", ""])
}

## A shared-string table reports the same root and XML limits as worksheet parsing.
expect {
	wrong = { path: "shared.xml", text: "<si xmlns='${sheet_ns}'/>" }
	valid = { path: "shared.xml", text: "<sst xmlns='${sheet_ns}'><si><t>test</t></si></sst>" }
	read_shared_strings(wrong, {}) == Err(UnexpectedRoot({ part: wrong.path, expected: "sst" }))
		and match read_shared_strings(valid, { max_xml_elements: 2 }) {
			Err(LimitExceeded({ limit: MaxXmlElements, max: 2, at: Part("shared.xml") })) => Bool.True
			_ => Bool.False
		}
}

# The arbitrary prefix confirms the namespace, not the spelling, determines
# whether the wrapper is markup compatibility.
alternate : Str, Str -> Str
alternate = |choice, fallback| "<compat:AlternateContent xmlns:compat='http://schemas.openxmlformats.org/markup-compatibility/2006'><compat:Choice xmlns:ext='urn:extension' Requires='ext'>${choice}</compat:Choice><compat:Fallback>${fallback}</compat:Fallback></compat:AlternateContent>"

alternate_with_fallback : Str -> Str
alternate_with_fallback = |body| alternate(body, body)

## Alternate content contributes its Fallback's rows, cells and caches, never its Choice's.
expect {
	values = |rows| rows.map(|row| (row.number, row.cells.map(|cell| (cell.column, cell.value))))
	rows = test_sheet(
		Str.join_with(
			[
				"<s:row/>",
				alternate("<s:row r='2'><s:c><s:v>9</s:v></s:c></s:row>", "<s:row r='2'><s:c><s:v>1</s:v></s:c></s:row><s:row r='3'/>"),
				"<s:row r='4'><s:c r='A4'/>${alternate("<s:c r='B4'><s:v>9</s:v></s:c>", "<s:c r='C4'><s:v>2</s:v></s:c>")}</s:row>",
				"<s:row><s:c r='C5'><s:f>1</s:f>${alternate("<s:v>9</s:v>", "<s:v>3</s:v>")}</s:c><s:c>${alternate("<s:v>9</s:v>", "")}</s:c></s:row>",
				alternate("<s:row r='6'/>", alternate("<s:row r='6'/>", "<s:row r='7'/>")),
			],
			"",
		),
	)?
	values(rows) == [
		(1, []),
		(2, [(1, Number(Xlsx.Number.("1")))]),
		(3, []),
		(4, [(1, Blank), (3, Number(Xlsx.Number.("2")))]),
		(5, [(3, Number(Xlsx.Number.("3"))), (4, Blank)]),
		(7, []),
	]
}

## A selected row is checked like any other, and the grid itself cannot be alternate content.
expect {
	part = "separate/data.xml"
	test_sheet("<s:row r='2'/>${alternate("", "<s:row r='1'/>")}") == Err(InvalidRow({ part, number: "1", reason: Order }))
		and test_worksheet(alternate_with_fallback("<s:sheetData><s:row/></s:sheetData>"), {}) == Err(UnsupportedWorksheetMarkup({ part: part }))
}

## Cell formats inside alternate content are counted from their Fallback.
expect {
	xfs = "<xf/>${alternate("<xf numFmtId='14'/><xf numFmtId='14'/>", "<xf numFmtId='164'/>")}<xf numFmtId='1'/>"
	rows = test_styled("<numFmt numFmtId='164' formatCode='0.0'/>", xfs, "<row><c s='1'><v>1</v></c><c s='2'><v>2</v></c></row>", Date1900)?
	rows.first()?.cells.map(|cell| cell.style.number_format()) == [Code("0.0"), Code("0")]
		and test_styled("", xfs, "<row><c s='3'/></row>", Date1900) == Err(Rows(InvalidCell({ part: "s.xml", reference: "A1", reason: Style })))
}

## A sheet with an empty relationship id has no part; Excel opens it as an empty worksheet.
expect {
	opened = test_open("<sheet name='Module' state='hidden' r:id=''/><sheet name='A' r:id='s'/>", "")?
	macro = opened.sheet("Module")?
	opened.sheets().map(|sheet| sheet.name()) == ["Module", "A"]
		and macro.visibility() == Hidden
		and macro.read_rows() == Ok([])
		and macro.with_rows([]).map_ok(|_| {}) == Err(MissingWorksheet("Module"))
		and test_open("<sheet name='A' r:id=''/><sheet name='a' r:id='s'/>", "").map_ok(|_| {}) == Err(InvalidSheet({ part: "book.xml", problem: DuplicateName("a") }))
}

## Worksheet-level drawing variants and similarly named foreign markup remain skippable.
expect {
	drawing = alternate_with_fallback("<s:drawing/>")
	foreign = "<other:AlternateContent xmlns:other='urn:other'/>"
	test_worksheet("<s:sheetData>${foreign}</s:sheetData>${drawing}", {}) == Ok([])
}

# Writer: XML namespace constants
xmlns_package : Str
xmlns_package = "http://schemas.openxmlformats.org/package/2006/content-types"

xmlns_relationships : Str
xmlns_relationships = "http://schemas.openxmlformats.org/package/2006/relationships"

xmlns_spreadsheetml : Str
xmlns_spreadsheetml = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

xmlns_office_document : Str
xmlns_office_document = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

content_type_prefix : Str
content_type_prefix = "application/vnd.openxmlformats-officedocument.spreadsheetml"

# Excel's limits on a sheet name and on a cell's text, in UTF-16 units.
max_sheet_name : U64
max_sheet_name = 31

max_cell_text : U64
max_cell_text = 32_767

# The cell formats of a created workbook: the default, a date, and a date
# and time.
created_formats : List(Xlsx.Style)
created_formats = [{ xf: 0, format: Code("General") }, { xf: 1, format: Code("yyyy-mm-dd") }, { xf: 2, format: Code("yyyy-mm-dd hh:mm:ss") }]

sheet_name_problem : Str -> Try({}, [Empty, TooLong, ForbiddenCharacter(Str), EdgeApostrophe, Reserved])
sheet_name_problem = |name| {
	if name.is_empty() {
		return Err(Empty)
	}
	if utf16_length(name) > max_sheet_name {
		return Err(TooLong)
	}
	bytes = name.to_utf8()
	var $index = 0.U64
	while $index < bytes.len() {
		byte = bytes.get($index) ?? 0
		# C0 controls, DEL and ASCII punctuation are one byte; a C1 control,
		# U+0080 to U+009F, is 0xC2 followed by 0x80 to 0x9F.
		next = bytes.get($index + 1) ?? 0
		if byte < 0x20 or byte == 0x7F or [':', '\\', '/', '?', '*', '[', ']'].contains(byte) {
			return Err(ForbiddenCharacter(Str.from_utf8_lossy([byte])))
		}
		if byte == 0xC2 and next >= 0x80 and next <= 0x9F {
			return Err(ForbiddenCharacter(Str.from_utf8_lossy([byte, next])))
		}
		$index = $index + 1
	}
	if name.starts_with("'") or name.ends_with("'") {
		return Err(EdgeApostrophe)
	}
	if Archive.ascii_lowercase(name) == "history" {
		return Err(Reserved)
	}
	Ok({})
}

# The length Excel counts: UTF-16 code units.
utf16_length : Str -> U64
utf16_length = |text|
	text.to_utf8().fold(0, |count, byte| if (byte >= 0xF0) count + 2 else if (byte >= 0x80 and byte < 0xC0) count else count + 1)

# YYYY-MM-DD, optionally followed by Thh:mm, seconds, a fraction of a
# second, and Z or an offset (ISO 8601's extended format).
is_iso_date : Str -> Bool
is_iso_date = |text| {
	bytes = text.to_utf8()
	digits = |start, count| bytes.len() >= start + count and bytes.sublist({ start, len: count }).all(is_digit)
	number = |start, count| bytes.sublist({ start, len: count }).fold(0.U32, |n, byte| n * 10 + (byte - '0').to_u32())
	at = |index| bytes.get(index) ?? 0
	if !(digits(0, 4) and at(4) == '-' and digits(5, 2) and at(7) == '-' and digits(8, 2)) {
		return Bool.False
	}
	year = number(0, 4)
	month = number(5, 2)
	day = number(8, 2)
	if month < 1 or month > 12 or day < 1 or day > days_in_month(year.to_u16_wrap(), month.to_u8_wrap()).to_u32() {
		return Bool.False
	}
	if bytes.len() == 10 {
		return Bool.True
	}
	if !(at(10) == 'T' and digits(11, 2) and at(13) == ':' and digits(14, 2) and number(11, 2) < 24 and number(14, 2) < 60) {
		return Bool.False
	}
	var $at = 16.U64
	if at($at) == ':' {
		if !(digits($at + 1, 2) and number($at + 1, 2) < 60) {
			return Bool.False
		}
		$at = $at + 3
		if at($at) == '.' {
			$at = $at + 1
			start = $at
			while is_digit(at($at)) and $at < bytes.len() {
				$at = $at + 1
			}
			if $at == start {
				return Bool.False
			}
		}
	}
	if $at == bytes.len() {
		Bool.True
	} else if at($at) == 'Z' {
		$at + 1 == bytes.len()
	} else if at($at) == '+' or at($at) == '-' {
		$at + 6 == bytes.len() and digits($at + 1, 2) and at($at + 3) == ':' and digits($at + 4, 2) and number($at + 1, 2) < 24 and number($at + 4, 2) < 60
	} else {
		Bool.False
	}
}

# A cell or a range of cells in A1 notation, as formula ranges are written.
is_range : Str -> Bool
is_range = |text|
	match text.split_first(":") {
		Ok({ before, after }) => Coordinate.parse(before).is_ok() and Coordinate.parse(after).is_ok()
		Err(_) => Coordinate.parse(text).is_ok()
	}

# What a value needs besides its coordinates: text Excel can hold and a
# well-formed ISO date.
value_problem : Xlsx.Value -> Try({}, [TextTooLong, IsoDate, ErrorCode, ..others])
value_problem = |value|
	match value {
		# UTF-8 never uses fewer bytes than UTF-16 uses code units.
		Text(text) if text.count_utf8_bytes() > max_cell_text and utf16_length(text) > max_cell_text => Err(TextTooLong)
		IsoDate(text) if !is_iso_date(text) => Err(IsoDate)
		# A cell holds one of the error values of ECMA-376; Excel refuses
		# others, its own newer errors included, as cell values.
		Error(Other(_)) => Err(ErrorCode)
		_ => Ok({})
	}

is_input : Xlsx.InputCell -> Bool
is_input = |cell|
	match cell {
		Cell(text) | Deleted(text) => Coordinate.parse(text).is_ok()
	}

formula_problem : Xlsx.Formula -> Try({}, [Formula, ..others])
formula_problem = |formula| {
	valid = match formula {
		Constant | Formula(_) => Bool.True
		SharedFormula({ role: Source({ range, .. }), .. }) => is_range(range)
		SharedFormula({ role: Member, .. }) => Bool.True
		ArrayFormula({ range, .. }) => is_range(range)
		DataTableFormula({ range, input }) =>
			is_range(range)
				and match input {
					Row(cell) | Column(cell) => is_input(cell)
					RowAndColumn(both) => is_input(both.row) and is_input(both.column)
				}
	}
	if (valid) Ok({}) else Err(Formula)
}

# Excel's row bound fits in seven ASCII digits. Pack the digits once per row
# in byte order so each cell reference can reuse them without a byte list.
RowNumber : { digits : U64, width : U8 }

pack_row_number : U32 -> RowNumber
pack_row_number = |row| {
	var $rest = row // 10
	var $digits = '0' + (row % 10).to_u64()
	var $width = 1.U8
	while $rest > 0 {
		$digits = $digits.shl_wrap(8).bitwise_or('0' + ($rest % 10).to_u64())
		$width = $width + 1
		$rest = $rest // 10
	}
	{ digits: $digits, width: $width }
}

append_row_number : List(U8), RowNumber -> List(U8)
append_row_number = |out, { digits, width }|
	digits.append_le_bytes_to(out, width) ?? crash "roc-xlsx bug: a row number exceeds eight bytes"

# A created worksheet: rows of values from A1, blanks left out. Each row is
# checked and written before the next is read.
created_worksheet : Str, List(List(Xlsx.Value)) -> Try(List(U8), [UnwritableRow({ sheet : Str, number : U64, reason : [Number] }), UnwritableCell({ sheet : Str, row : U64, column : U64, reason : [Column, TextTooLong, IsoDate, ErrorCode] }), ..others])
created_worksheet = |sheet, values| {
	tags = row_tags("")
	var $xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<worksheet xmlns=\"${xmlns_spreadsheetml}\"><sheetData>".to_utf8()
	row_count = values.len()
	var $index = 0.U64
	while $index < row_count {
		row_values = values.get($index) ?? crash "roc-xlsx bug: a created row is out of bounds"
		$index = $index.plus_wrap(1)
		column_count = row_values.len()
		var $number = { digits: 0.U64, width: 0.U8 }
		var $column = 0.U64
		while $column < column_count {
			value = row_values.get($column) ?? crash "roc-xlsx bug: a created cell is out of bounds"
			$column = $column.plus_wrap(1)
			if value != Blank {
				if $index > Coordinate.max_row.to_u64() {
					return Err(UnwritableRow({ sheet, number: $index, reason: Number }))
				}
				if $column > Coordinate.max_column.to_u64() {
					return Err(UnwritableCell({ sheet, row: $index, column: $column, reason: Column }))
				}
				value_problem(value) ? |reason| UnwritableCell({ sheet, row: $index, column: $column, reason })
				format = match value {
					DateTime(date_time) => if (is_whole(date_time.serial().to_f64())) 1 else 2
					_ => 0
				}
				style = created_formats.get(format) ?? { xf: 0, format: Code("General") }
				if $number.width == 0 {
					$number = pack_row_number($index.to_u32_wrap())
					$xml = append_row_number(append_bytes($xml, tags.row_open), $number).concat("\">".to_utf8())
				}
				$xml = write_cell($xml, tags, $number, { column: $column.to_u32_wrap(), value, formula: Constant, style }, Date1900, [])
			}
		}
		if $number.width != 0 {
			$xml = append_bytes($xml, tags.row_close)
		}
	}
	Ok($xml.concat("</sheetData></worksheet>".to_utf8()))
}

is_whole : F64 -> Bool
is_whole = |value|
	match value.floor_to_i64_try() {
		Ok(whole) => whole.to_f64() == value
		Err(_) => Bool.False
	}

# Rows given for an edit: in increasing order within Excel's grid, with
# formats the workbook has and values Excel can hold.
check_rows : Str, List(Xlsx.Row), U64 -> Try({}, Xlsx.EditError)
check_rows = |sheet, rows, format_count| {
	var $previous = 0.U32
	for row in rows {
		number = row.number
		if number == 0 or number > Coordinate.max_row {
			return Err(UnwritableRow({ sheet, number: number.to_u64(), reason: Number }))
		}
		if number <= $previous {
			return Err(UnwritableRow({ sheet, number: number.to_u64(), reason: Order }))
		}
		$previous = number
		var $column = 0.U32
		for cell in row.cells {
			invalid = |reason| UnwritableCell({ sheet, row: number.to_u64(), column: cell.column.to_u64(), reason })
			if cell.column == 0 or cell.column > Coordinate.max_column {
				return Err(invalid(Column))
			}
			if cell.column <= $column {
				return Err(invalid(Order))
			}
			$column = cell.column
			if cell.style.xf_index().to_u64() >= format_count {
				return Err(invalid(Style))
			}
			value_problem(cell.value) ? |reason| invalid(reason)
			formula_problem(cell.formula) ? |reason| invalid(reason)
		}
	}
	Ok({})
}

# Keep a reusable tag or row-number buffer borrowed during the copy.
append_bytes : List(U8), List(U8) -> List(U8)
append_bytes = |out, bytes| out.append_sublist(bytes, { start: 0, len: bytes.len() })

# Precompute the markup that depends only on the worksheet's namespace prefix.
RowTags : {
	row_open : List(U8),
	row_close : List(U8),
	cell_open : List(U8),
	cell_close : List(U8),
	formula_open : List(U8),
	formula_close : List(U8),
	value_open : List(U8),
	value_close : List(U8),
	inline_open : List(U8),
	inline_close : List(U8),
}

row_tags : Str -> RowTags
row_tags = |prefix| {
	row_open: "<${prefix}row r=\"".to_utf8(),
	row_close: "</${prefix}row>".to_utf8(),
	cell_open: "<${prefix}c r=\"".to_utf8(),
	cell_close: "</${prefix}c>".to_utf8(),
	formula_open: "<${prefix}f".to_utf8(),
	formula_close: "</${prefix}f>".to_utf8(),
	value_open: "<${prefix}v>".to_utf8(),
	value_close: "</${prefix}v></${prefix}c>".to_utf8(),
	inline_open: "<${prefix}is><${prefix}t xml:space=\"preserve\">".to_utf8(),
	inline_close: "</${prefix}t></${prefix}is></${prefix}c>".to_utf8(),
}

# A sheetData element, written directly into a growing buffer.
sheet_data : List(U8), Str, List(Xlsx.Row), [Date1900, Date1904], Dict(U32, List((Str, Str))), Dict(U64, Kept) -> List(U8)
sheet_data = |out, prefix, rows, system, row_attributes, kept| {
	tags = row_tags(prefix)
	var $xml = out.concat("<${prefix}sheetData>".to_utf8())
	for row in rows {
		number = pack_row_number(row.number)
		$xml = append_row_number(append_bytes($xml, tags.row_open), number).append('"')
		for (name, value) in row_attributes.get(row.number) ?? [] {
			$xml = write_attribute($xml, name, value)
		}
		$xml = $xml.append('>')
		for cell in row.cells {
			$xml = write_cell($xml, tags, number, cell, system, kept_attributes(kept, row.number, cell))
		}
		$xml = append_bytes($xml, tags.row_close)
	}
	$xml.concat("</${prefix}sheetData>".to_utf8())
}

# A cell as read, with the attributes the Cell record does not model, such
# as cm, vm and ph.
Kept : { cell : Xlsx.Cell, attributes : List((Str, Str)) }

kept_key : U32, U32 -> U64
kept_key = |row, column| row.to_u64() * 65_536 + column.to_u64()

# A cell written back as it was read keeps its other attributes. A changed
# cell does not: they described what it held before.
kept_attributes : Dict(U64, Kept), U32, Xlsx.Cell -> List((Str, Str))
kept_attributes = |kept, row, cell|
	if kept.is_empty() {
		[]
	} else {
		match kept.get(kept_key(row, cell.column)) {
			Ok(original) if original.cell == cell => original.attributes
			_ => []
		}
	}

# Attribute names and values come from the XML reader or known literals.
# Character references preserve whitespace through XML attribute normalization.
attribute_special : Parser.Utf8.ByteClass
attribute_special = Parser.Utf8.ByteClass.from_predicate(|byte| byte == '&' or byte == '<' or byte == '"' or byte == '\t' or byte == '\n' or byte == '\r')

write_attribute : List(U8), Str, Str -> List(U8)
write_attribute = |out, name, value| {
	bytes = value.to_utf8()
	var $xml = out.append(' ').concat(name.to_utf8()).concat("=\"".to_utf8())
	var $start = 0.U64
	while Bool.True {
		at = Parser.Utf8.find_any(bytes, $start, attribute_special)
		$xml = $xml.append_sublist(bytes, { start: $start, len: at - $start })
		if at == bytes.len() {
			return $xml.append('"')
		}
		escaped = match bytes.get(at) {
			Ok('&') => "&amp;"
			Ok('<') => "&lt;"
			Ok('"') => "&quot;"
			Ok('\t') => "&#9;"
			Ok('\n') => "&#10;"
			Ok('\r') => "&#13;"
			_ => crash "roc-xlsx bug: attribute scan stopped at an ordinary byte"
		}
		$xml = append_bytes($xml, escaped.to_utf8())
		$start = at + 1
	}
}

## One pass preserves literal entities, attribute whitespace, and UTF-8.
expect {
	value = "&amp;\"<>\t\n\ré"
	escaped = "<row p:example=\"&amp;amp;&quot;&lt;>&#9;&#10;&#13;é\""
	write_attribute("<row".to_utf8(), "p:example", value) == escaped.to_utf8()
}

write_cell : List(U8), RowTags, RowNumber, Xlsx.Cell, [Date1900, Date1904], List((Str, Str)) -> List(U8)
write_cell = |out, tags, row, cell, system, extra| {
	xf = cell.style.xf_index()
	address = append_bytes(out, tags.cell_open)
	with_column = Coordinate.append_column(address, cell.column)
	opened = append_row_number(with_column, row).append('"')
	with_style = if (xf == 0) opened else opened.concat(" s=\"".to_utf8()).concat(xf.to_str().to_utf8()).append('"')
	# A formula's string result is a cached value; a constant is inline.
	kind = match cell.value {
		Text(_) if cell.formula == Constant => " t=\"inlineStr\"".to_utf8()
		Text(_) => " t=\"str\"".to_utf8()
		Boolean(_) => " t=\"b\"".to_utf8()
		Error(_) => " t=\"e\"".to_utf8()
		IsoDate(_) => " t=\"d\"".to_utf8()
		_ => []
	}
	var $xml = if (kind.is_empty()) with_style else with_style.concat(kind)
	for (name, value) in extra {
		$xml = write_attribute($xml, name, value)
	}
	body = write_formula($xml.append('>'), tags, cell.formula)
	match cell.value {
		Blank => append_bytes(body, tags.cell_close)
		# Without xml:space, Excel trims leading and trailing whitespace.
		Text(text) if cell.formula == Constant =>
			append_bytes(write_xml_text(append_bytes(body, tags.inline_open), text), tags.inline_close)
		Text(text) => append_bytes(write_xml_text(append_bytes(body, tags.value_open), text), tags.value_close)
		# Excel refuses a number spelled with a leading plus sign.
		Number(number) => write_value(body, tags, number.to_str().drop_prefix("+"))
		DateTime(date_time) => write_value(body, tags, serial_in(date_time, system))
		Boolean(boolean) => write_value(body, tags, if (boolean) "1" else "0")
		Error(error) => write_value(body, tags, cell_error_code(error))
		IsoDate(text) => write_value(body, tags, text)
	}
}

# These values are already checked and contain no XML markup.
write_value : List(U8), RowTags, Str -> List(U8)
write_value = |out, tags, text| append_bytes(append_bytes(out, tags.value_open).concat(text.to_utf8()), tags.value_close)

write_formula : List(U8), RowTags, Xlsx.Formula -> List(U8)
write_formula = |out, tags, formula| {
	f = |attributes, text| {
		var $xml = append_bytes(out, tags.formula_open)
		for (name, value) in attributes {
			$xml = write_attribute($xml, name, value)
		}
		append_bytes(write_xml_text($xml.append('>'), text), tags.formula_close)
	}
	match formula {
		Constant => out
		Formula(text) => f([], text)
		SharedFormula({ group, role: Source({ text, range }) }) => f([("t", "shared"), ("ref", range), ("si", group.to_str())], text)
		SharedFormula({ group, role: Member }) => f([("t", "shared"), ("si", group.to_str())], "")
		ArrayFormula({ text, range }) => f([("t", "array"), ("ref", range)], text)
		DataTableFormula({ range, input }) => {
			inputs = match input {
				Row(Cell(row)) => [("t", "dataTable"), ("ref", range), ("dtr", "1"), ("r1", row)]
				Row(Deleted(row)) => [("t", "dataTable"), ("ref", range), ("dtr", "1"), ("r1", row), ("del1", "1")]
				Column(Cell(column)) => [("t", "dataTable"), ("ref", range), ("r1", column)]
				Column(Deleted(column)) => [("t", "dataTable"), ("ref", range), ("r1", column), ("del1", "1")]
				RowAndColumn({ row, column }) => {
					(first, first_deleted) = match row {
						Cell(text) => (text, Bool.False)
						Deleted(text) => (text, Bool.True)
					}
					(second, second_deleted) = match column {
						Cell(text) => (text, Bool.False)
						Deleted(text) => (text, Bool.True)
					}
					common = [("t", "dataTable"), ("ref", range), ("dt2D", "1"), ("r1", first), ("r2", second)]
					row_input = if (first_deleted) common.append(("del1", "1")) else common
					if (second_deleted) row_input.append(("del2", "1")) else row_input
				}
			}
			f(inputs, "")
		}
	}
}

# A serial in the workbook's date system; the systems are 1,462 days apart.
serial_in : Xlsx.DateTime, [Date1900, Date1904] -> Str
serial_in = |date_time, system| {
	serial = date_time.serial()
	shift = match (date_time.system(), system) {
		(Date1904, Date1900) => 1462
		(Date1900, Date1904) => -1462
		_ => 0
	}
	if shift == 0 {
		serial.to_str()
	} else {
		(serial.to_f64() + shift).to_str()
	}
}

cell_error_code : Xlsx.CellError -> Str
cell_error_code = |error|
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

render_document : Str, Dict(Str, Str), List(Node) -> List(U8)
render_document = |name, attributes, children|
	match Element.new(name, attributes, children) {
		Ok(root) => Document.render(root).to_utf8()
		Err(_) => crash "roc-xlsx bug: a created metadata part is not well-formed"
	}

# The metadata parts of a created workbook, in archive order.
package_parts : List(Str) -> List({ path : Str, content : List(U8) })
package_parts = |names| {
	numbered = names.map_with_index(|name, index| { name, number: (index + 1).to_str() })
	override = |part, kind| Node.element("Override", Dict.from_list([("PartName", part), ("ContentType", "${content_type_prefix}.${kind}+xml")]), [])
	relationship = |id, kind, target| Node.element("Relationship", Dict.from_list([("Id", id), ("Type", "${xmlns_office_document}/${kind}"), ("Target", target)]), [])
	content_types = render_document(
		"Types",
		Dict.single("xmlns", xmlns_package),
		[
			Node.element("Default", Dict.from_list([("Extension", "rels"), ("ContentType", "application/vnd.openxmlformats-package.relationships+xml")]), []),
			Node.element("Default", Dict.from_list([("Extension", "xml"), ("ContentType", "application/xml")]), []),
			override("/xl/workbook.xml", "sheet.main"),
			override("/xl/styles.xml", "styles"),
		].concat(numbered.map(|sheet| override("/xl/worksheets/sheet${sheet.number}.xml", "worksheet"))),
	)
	package_rels = render_document("Relationships", Dict.single("xmlns", xmlns_relationships), [relationship("rId1", "officeDocument", "xl/workbook.xml")])
	workbook = render_document(
		"workbook",
		Dict.from_list([("xmlns", xmlns_spreadsheetml), ("xmlns:r", xmlns_office_document)]),
		[Node.element("sheets", Dict.empty(), numbered.map(|sheet| Node.element("sheet", Dict.from_list([("name", sheet.name), ("sheetId", sheet.number), ("r:id", "rId${sheet.number}")]), [])))],
	)
	workbook_rels = render_document(
		"Relationships",
		Dict.single("xmlns", xmlns_relationships),
		numbered
			.map(|sheet| relationship("rId${sheet.number}", "worksheet", "worksheets/sheet${sheet.number}.xml"))
			.append(relationship("rId${(names.len() + 1).to_str()}", "styles", "styles.xml")),
	)
	[
		{ path: "[Content_Types].xml", content: content_types },
		{ path: "_rels/.rels", content: package_rels },
		{ path: "xl/workbook.xml", content: workbook },
		{ path: "xl/_rels/workbook.xml.rels", content: workbook_rels },
		{ path: "xl/styles.xml", content: styles_xml },
	]
}

# The stylesheet of a created workbook: the parts Excel requires, and the
# cell formats of created_formats.
styles_xml : List(U8)
styles_xml = {
	e = |name, attributes, children| Node.element(name, Dict.from_list(attributes), children)
	xf = |id| e("xf", [("numFmtId", id), ("fontId", "0"), ("fillId", "0"), ("borderId", "0"), ("xfId", "0")].concat(if (id == "0") [] else [("applyNumberFormat", "1")]), [])
	render_document(
		"styleSheet",
		Dict.single("xmlns", xmlns_spreadsheetml),
		[
			e("numFmts", [("count", "2")], [e("numFmt", [("numFmtId", "164"), ("formatCode", "yyyy-mm-dd")], []), e("numFmt", [("numFmtId", "165"), ("formatCode", "yyyy-mm-dd hh:mm:ss")], [])]),
			e("fonts", [("count", "1")], [e("font", [], [e("sz", [("val", "11")], []), e("name", [("val", "Calibri")], [])])]),
			e("fills", [("count", "2")], [e("fill", [], [e("patternFill", [("patternType", "none")], [])]), e("fill", [], [e("patternFill", [("patternType", "gray125")], [])])]),
			e("borders", [("count", "1")], [e("border", [], ["left", "right", "top", "bottom", "diagonal"].map(|side| e(side, [], [])))]),
			e("cellStyleXfs", [("count", "1")], [e("xf", [("numFmtId", "0"), ("fontId", "0"), ("fillId", "0"), ("borderId", "0")], [])]),
			e("cellXfs", [("count", "3")], [xf("0"), xf("164"), xf("165")]),
			e("cellStyles", [("count", "1")], [e("cellStyle", [("name", "Normal"), ("xfId", "0"), ("builtinId", "0")], [])]),
		],
	)
}

# ── Edits ──

# What an edit needs to know about the workbook beyond its sheets: the
# parts that record calculation, which an edit makes stale.
Metadata : { workbook : Str, relationships : Str, calc_chain : [NoChain, Chain({ part : Str, id : Str })] }

# An element of a part, with the source range of its start tag and, for the
# root and its children, of the whole element. Elements are recorded to a
# depth of two below the root.
Mark : { depth : U64, name : Xml.Namespaced.Name, attributes : List(Xml.Namespaced.SourceAttribute), start : U64, tag_end : U64, end : U64 }

MarkState : { depth : U64, root_child : U64, marks : List(Mark), declaration : [NoDeclaration, Declaration({ start : U64, end : U64 })] }

marks : Part, Xlsx.Limits -> Try({ marks : List(Mark), declaration : [NoDeclaration, Declaration({ start : U64, end : U64 })] }, Failure)
marks = |part, limits| {
	props : Xml.ReaderProps
	props = { max_depth: limits.max_xml_depth, max_elements: limits.max_xml_elements, max_attributes: limits.max_xml_attributes }
	initial : MarkState
	initial = { depth: 0, root_child: 0, marks: [], declaration: NoDeclaration }
	read = Xml.Namespaced.fold_source(
		part.text,
		props,
		initial,
		|state, event|
			match event {
				Start({ name, attributes, span, empty }) => {
					depth = state.depth
					# Elements below the root's children are recorded by their
					# start tags only: only the root's children are replaced or
					# removed whole, so only their ends are tracked.
					recorded = if (depth <= 2) state.marks.append({ depth, name, attributes, start: span.start, tag_end: span.end, end: span.end }) else state.marks
					root_child = if (depth == 1) recorded.len() - 1 else state.root_child
					{ ..state, depth: if (empty) depth else depth + 1, root_child, marks: recorded }
				}
				End(span) => {
					depth = state.depth - 1
					if depth > 1 {
						{ ..state, depth }
					} else {
						index = if (depth == 0) 0 else state.root_child
						recorded = state.marks
						closed = match recorded.get(index) {
							Ok(mark) => recorded.set(index, { ..mark, end: span.end }) ?? recorded
							Err(_) => recorded
						}
						{ ..state, depth, marks: closed }
					}
				}
				Declaration(span) => { ..state, declaration: Declaration(span) }
				_ => state
			},
	) ? |error| xml_failure(part.path, error)
	Ok({ marks: read.marks, declaration: read.declaration })
}

qualified : Xml.Namespaced.Name -> Str
qualified = |name|
	match name.prefix {
		Prefix(prefix) => "${prefix}:${name.local}"
		Unprefixed => name.local
	}

name_prefix : Xml.Namespaced.Name -> Str
name_prefix = |name|
	match name.prefix {
		Prefix(prefix) => "${prefix}:"
		Unprefixed => ""
	}

source_attribute : List(Xml.Namespaced.SourceAttribute), Str -> Try(Xml.Namespaced.SourceAttribute, [Missing])
source_attribute = |attributes, local|
	attributes.find_first(|item| item.name.namespace == NoNamespace and item.name.local == local).map_err(|_| Missing)

# Replace source ranges of a part's text, given in order. Each insertion
# writes into the output buffer. A part read from UTF-16 is written back
# as UTF-8, so its declaration says so.
splice : Part, [NoDeclaration, Declaration({ start : U64, end : U64 })], List({ start : U64, end : U64, write : List(U8) -> List(U8) }) -> List(U8)
splice = |part, declaration, edits| {
	bytes = part.text.to_utf8()
	declared = match declaration {
		Declaration(span) if Archive.ascii_lowercase(Str.from_utf8_lossy(bytes.sublist({ start: span.start, len: span.end - span.start }))).contains("utf-16") =>
			[{ start: span.start, end: span.end, write: |out| out.concat("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>".to_utf8()) }]
		_ => []
	}
	var $out = List.with_capacity(bytes.len())
	var $at = 0.U64
	for { start, end, write } in declared.concat(edits) {
		with_prefix = $out.concat(bytes.sublist({ start: $at, len: start - $at }))
		$out = write(with_prefix)
		$at = end
	}
	$out.concat(bytes.sublist({ start: $at, len: bytes.len() - $at }))
}

# Collecting row attributes during edits is faster with the integer
# builtin after checking the decimal XML spelling.
edit_row_index : Str -> Try(U32, [InvalidIndex])
edit_row_index = |raw| {
	value = trim_xml_space(raw)
	digits = if (value.starts_with("+")) value.to_utf8().drop_first(1) else value.to_utf8()
	if digits.is_empty() or !digits.all(is_digit) {
		Err(InvalidIndex)
	} else {
		U32.from_str(value).map_err(|_| InvalidIndex)
	}
}

keep_row_attribute : Xml.Namespaced.Name -> Bool
keep_row_attribute = |name| !(name.namespace == NoNamespace and (name.local == "r" or name.local == "spans"))

# A literal hint used to decide whether to revisit cells with attributes.
# Match the same three byte sequences anywhere in the XML source.
has_cell_metadata_marker : Str -> Bool
has_cell_metadata_marker = |text| {
	bytes = text.to_utf8()
	length = bytes.len()
	first_c = U8x16.splat('c')
	first_v = U8x16.splat('v')
	first_p = U8x16.splat('p')
	second_m = U8x16.splat('m')
	second_h = U8x16.splat('h')
	equals = U8x16.splat('=')
	var $at = 0.U64
	# Each candidate start needs two following bytes, including lane 15.
	vector_end = length.minus_saturated(17)
	while $at < vector_end {
		first = U8x16.load(bytes, $at) ?? crash "roc-xlsx bug: metadata marker vector starts outside the source"
		second = U8x16.load(bytes, $at + 1) ?? crash "roc-xlsx bug: metadata marker second byte is outside the source"
		third = U8x16.load(bytes, $at + 2) ?? crash "roc-xlsx bug: metadata marker third byte is outside the source"
		cv = first.eq_lanes(first_c).bitwise_or(first.eq_lanes(first_v))
		cm_or_vm = cv.bitwise_and(second.eq_lanes(second_m))
		ph = first.eq_lanes(first_p).bitwise_and(second.eq_lanes(second_h))
		markers = cm_or_vm.bitwise_or(ph).bitwise_and(third.eq_lanes(equals))
		if markers.sum_lanes() != 0 {
			return Bool.True
		}
		$at = $at + 16
	}
	while $at < length.minus_saturated(2) {
		first = bytes.get($at) ?? 0
		second = bytes.get($at + 1) ?? 0
		if bytes.get($at + 2) == Ok('=') and (((first == 'c' or first == 'v') and second == 'm') or (first == 'p' and second == 'h')) {
			return Bool.True
		}
		$at = $at + 1
	}
	Bool.False
}

## The marker shortcut agrees with the three literal substring tests,
## including cross-block starts, scalar tails, and unrelated XML text.
expect {
	parts = ["", "c", "cm", "cm=", "vm=", "ph=", "cph=", "xvm=cph=", "cm=vm=ph=", "vcm=", "phm=", "hm=", "cvh=", "vm =", "VM=", "cm~~=", "pH=", "cm='value'", "ph=\"value\"", "cm ='value'", "<!-- vcm= -->", "🎉ph=é", "évm =世界"]
	tails = ["", "z", "zz", "zzz", "é🎉", "0123456789abcdef0123456"]
	var $agrees = Bool.True
	for alignment in U64.to(0, 32) {
		prefix = Str.repeat("z", alignment)
		for part in parts {
			for tail in tails {
				value = "${prefix}${part}${tail}"
				expected = ["cm=", "vm=", "ph="].any(|marker| value.contains(marker))
				$agrees = $agrees and has_cell_metadata_marker(value) == expected
			}
		}
	}
	$agrees
}

# The worksheet's text with its rows replaced. Everything outside the
# sheetData element stays as it was, but for the dimension element, which
# would no longer describe the rows. A row keeps the attributes it had in
# the file, such as its height, except the column span hint.
edited_worksheet : Part, Xlsx.Limits, Context, List(Xlsx.Row) -> Try(List(U8), Failure)
edited_worksheet = |part, limits, context, rows| {
	system = context.system
	read = marks(part, limits)?
	grid = read.marks.find_first(|mark| mark.depth == 1 and is_sheet_name(mark.name, "sheetData")) ? |_| InvalidContainer({ part: part.path, name: "sheetData", reason: Missing })
	in_grid = |mark| mark.depth == 2 and mark.start > grid.start and mark.end <= grid.end
	# Most rows only declare the coordinate and column-span hints that we
	# regenerate or omit. Avoid parsing their numbers when no attributes survive.
	var $selection = NoRowAttributes
	for mark in read.marks {
		if in_grid(mark) {
			if is_alternate_content(mark.name) {
				$selection = AlternateRows
				break
			}
			if $selection == NoRowAttributes and is_sheet_name(mark.name, "row") and mark.attributes.any(|item| keep_row_attribute(item.name)) {
				$selection = RowAttributes
			}
		}
	}
	attributes = match $selection {
		NoRowAttributes => Dict.empty()
		AlternateRows => {
			# The rows a reader sees, alternate content selected as it selects it.
			parsed = fold_elements(
				part,
				limits,
				Spreadsheet,
				["worksheet", "sheetData", "row"],
				WorksheetGrid,
				{ previous: 0.U32, rows: Dict.empty() },
				|state, row| {
					number = match attribute(row.attributes, "r") {
						Ok(raw) => edit_row_index(raw) ?? (state.previous + 1)
						Err(_) => state.previous + 1
					}
					kept = row.attributes
						.keep_if(|item| keep_row_attribute(item.name))
						.map(|item| (qualified(item.name), item.value))
					Ok({ previous: number, rows: if (kept.is_empty()) state.rows.remove(number) else state.rows.insert(number, kept) })
				},
			)?
			parsed.rows
		}
		RowAttributes => {
			var $state = { previous: 0.U32, rows: Dict.empty() }
			for mark in read.marks {
				if in_grid(mark) and is_sheet_name(mark.name, "row") {
					number = match source_attribute(mark.attributes, "r") {
						Ok(item) => edit_row_index(item.value) ?? ($state.previous + 1)
						Err(_) => $state.previous + 1
					}
					kept = mark.attributes
						.keep_if(|item| keep_row_attribute(item.name))
						.map(|item| (qualified(item.name), item.value))
					$state = { previous: number, rows: if (kept.is_empty()) $state.rows.remove(number) else $state.rows.insert(number, kept) }
				}
			}
			$state.rows
		}
	}
	# Cells with attributes beyond r, s and t are read again only in sheets
	# that have such attributes at all.
	kept =
		if has_cell_metadata_marker(part.text) {
			kept_cells(part, limits, context)?
		} else {
			Dict.empty()
		}
	prefix = name_prefix(grid.name)
	dimension = read.marks
		.keep_if(|mark| mark.depth == 1 and is_sheet_name(mark.name, "dimension"))
		.map(|mark| { start: mark.start, end: mark.end, write: |out| out })
	replaced = { start: grid.start, end: grid.end, write: |out| sheet_data(out, prefix, rows, system, attributes, kept) }
	# CT_Worksheet puts dimension before sheetData.
	edits = dimension.keep_if(|mark| mark.start < grid.start).append(replaced).concat(dimension.keep_if(|mark| mark.start > grid.end))
	Ok(splice(part, read.declaration, edits))
}

## An edit keeps row attributes from the selected fallback after ordinary rows.
expect {
	branch = alternate("<s:row ht='99'/>", "<s:row ht='27'/>")
	part = { path: "sheet.xml", text: "<s:worksheet xmlns:s='${sheet_ns}'><s:sheetData><s:row r='1' ht='18'/>${branch}</s:sheetData></s:worksheet>" }
	context = { strings: [], formats: [general_format], system: Date1900 }
	rows = [{ number: 1, cells: [] }, { number: 2, cells: [] }]
	text = Str.from_utf8(edited_worksheet(part, {}, context, rows)?)?
	text.contains("<s:row r=\"1\" ht=\"18\">") and text.contains("<s:row r=\"2\" ht=\"27\">")
}

# The cells of a worksheet that have attributes the Cell record does not
# model, keyed by coordinate, alternate content selected as for reading.
kept_cells : Part, Xlsx.Limits, Context -> Try(Dict(U64, Kept), Failure)
kept_cells = |part, limits, context| {
	read = fold_elements(
		part,
		limits,
		Spreadsheet,
		["worksheet", "sheetData", "row"],
		WorksheetGrid,
		{ previous: 0.U32, cells: Dict.empty() },
		|state, element| {
			row = read_row(part.path, context, state.previous, element)?
			var $column = 0.U32
			var $at = 0.U64
			var $cells = state.cells
			for child in selected(element.children) {
				match child {
					Branch(c, _) | Leaf(c, _) if c.kind == CellNode or c.kind == CellValueNode => {
						cell = row.cells.get($at) ? |_| InvalidContainer({ part: part.path, name: "row", reason: Missing })
						$at = $at + 1
						$column = cell.column
						extra = expanded_attributes(c.attributes)
							.keep_if(|item| !(item.name.namespace == NoNamespace and ["r", "s", "t"].contains(item.name.local)))
							.map(|item| (qualified(item.name), item.value))
						if !extra.is_empty() {
							$cells = $cells.insert(kept_key(row.number, $column), { cell, attributes: extra })
						}
					}
					_ => {}
				}
			}
			Ok({ previous: row.number, cells: $cells })
		},
	)?
	Ok(read.cells)
}

# Mark the workbook for recalculation and drop its calculation chain, both
# stale once cells change. Excel rebuilds the chain.
recalculate : Archive, Xlsx.Limits, Metadata -> Try(Archive, Failure)
recalculate = |archive, limits, metadata| {
	workbook = read_part(archive, limits, metadata.workbook, MaxMetadataBytes)?
	with_recalc = archive.replace(workbook.path, full_calculation(workbook, limits)?)
	match metadata.calc_chain {
		NoChain => Ok(with_recalc)
		Chain({ part, id }) =>
			match with_recalc.part_name(part) {
				Err(_) => Ok(with_recalc)
				Ok(chain) => {
					rels = read_part(with_recalc, limits, metadata.relationships, MaxMetadataBytes)?
					without_rel = without_element(rels, limits, "Relationship", |item| source_attribute(item.attributes, "Id").map_ok(|found| found.value) == Ok(id))?
					types = read_part(with_recalc, limits, "[Content_Types].xml", MaxMetadataBytes)?
					target = Archive.ascii_lowercase("/${chain}")
					without_type = without_element(types, limits, "Override", |item| source_attribute(item.attributes, "PartName").map_ok(|found| Archive.ascii_lowercase(trim_xml_space(found.value))) == Ok(target))?
					Ok(with_recalc.replace(rels.path, without_rel).replace(types.path, without_type).remove(chain))
				}
			}
	}
}

# A part's text without the children of its root with the given local
# name that satisfy the predicate.
without_element : Part, Xlsx.Limits, Str, (Mark -> Bool) -> Try(List(U8), Failure)
without_element = |part, limits, local, matches| {
	read = marks(part, limits)?
	edits = read.marks
		.keep_if(|mark| mark.depth == 1 and mark.name.local == local and matches(mark))
		.map(|mark| { start: mark.start, end: mark.end, write: |out| out })
	Ok(splice(part, read.declaration, edits))
}

# The workbook part with calcPr asking for a full calculation on load.
# Missing, calcPr goes where CT_Workbook's sequence puts it, after the
# elements that precede it.
full_calculation : Part, Xlsx.Limits -> Try(List(U8), Failure)
full_calculation = |part, limits| {
	read = marks(part, limits)?
	root = read.marks.first() ? |_| UnexpectedRoot({ part: part.path, expected: "workbook" })
	children = read.marks.keep_if(|mark| mark.depth == 1)
	edits = match children.find_first(|mark| is_sheet_name(mark.name, "calcPr")) {
		Ok(calc) =>
			match source_attribute(calc.attributes, "fullCalcOnLoad") {
				Ok(item) if ["1", "true"].contains(trim_xml_space(item.value)) => []
				Ok(item) => [{ start: item.span.start, end: item.span.end, write: |out| out.concat("fullCalcOnLoad=\"1\"".to_utf8()) }]
				Err(_) => {
					after_name = calc.start + 1 + qualified(calc.name).count_utf8_bytes()
					[{ start: after_name, end: after_name, write: |out| out.concat(" fullCalcOnLoad=\"1\"".to_utf8()) }]
				}
			}
		Err(_) => {
			before = ["fileVersion", "fileSharing", "workbookPr", "workbookProtection", "bookViews", "sheets", "functionGroups", "externalReferences", "definedNames"]
			at = children.keep_if(|mark| in_family(mark.name, Spreadsheet) and before.contains(mark.name.local)).last().map_ok(|mark| mark.end) ?? root.tag_end
			[{ start: at, end: at, write: |out| out.concat("<${name_prefix(root.name)}calcPr fullCalcOnLoad=\"1\"/>".to_utf8()) }]
		}
	}
	Ok(splice(part, read.declaration, edits))
}

# The calculation chain the workbook relates to, if any.
calc_chain : Str, Dict(Str, Relationship) -> Try([NoChain, Chain({ part : Str, id : Str })], Failure)
calc_chain = |workbook, relationships| {
	wanted = "${office_rel_ns}/calcChain"
	wanted_strict = "${strict_office_rel_ns}/calcChain"
	var $found = NoChain
	for (id, rel) in relationships.to_list() {
		if rel.kind == wanted or rel.kind == wanted_strict {
			$found = Chain({ part: resolve_target(workbook, rel)?, id })
		}
	}
	Ok($found)
}

# Bytes which may need XML escaping or Excel's _xHHHH_ encoding. Every
# other byte can be copied verbatim, including UTF-8 continuation bytes.
cell_text_special : Parser.Utf8.ByteClass
cell_text_special = Parser.Utf8.ByteClass.from_predicate(|byte| (byte < 0x20 and byte != '\t' and byte != '\n') or byte == '&' or byte == '<' or byte == '>' or byte == '_' or byte == 0xEF)

# Escape XML markup and encode characters XML cannot express. Excel also
# expects carriage returns as _x000D_. Protect a literal _xHHHH even without
# its final underscore, which can come from encoding the next character.
write_xml_text : List(U8), Str -> List(U8)
write_xml_text = |out, text| {
	bytes = text.to_utf8()
	len = bytes.len()
	var $xml = out
	var $start = 0.U64
	var $search = 0.U64
	while $search < len {
		at = Parser.Utf8.find_any(bytes, $search, cell_text_special)
		if at == len {
			break
		}
		byte = bytes.get(at) ?? 0
		# Every emitted escape fits in one little-endian word.
		(escaped, escaped_len, consumed) = match byte {
			'&' => (0x0000_003B_706D_6126.U64, 5, 1) # &amp;
			'<' => (0x0000_0000_3B74_6C26.U64, 4, 1) # &lt;
			'>' => (0x0000_0000_3B74_6726.U64, 4, 1) # &gt;
			'_' if starts_excel_escape(bytes, at + 1) => (0x005F_4635_3030_785F.U64, 7, 1) # _x005F_
			0xEF if bytes.get(at + 1) == Ok(0xBF) =>
				match bytes.get(at + 2) {
					Ok(0xBE) => (0x005F_4546_4646_785F.U64, 7, 3) # _xFFFE_
					Ok(0xBF) => (0x005F_4646_4646_785F.U64, 7, 3) # _xFFFF_
					_ => (0, 0, 1)
				}
			_ if byte < 0x20 => (control_escape_word(byte), 7, 1)
			_ => (0, 0, 1)
		}
		$search = at + consumed
		if escaped_len > 0 {
			plain = $xml.append_sublist(bytes, { start: $start, len: at - $start })
			$xml = escaped.append_le_bytes_to(plain, escaped_len) ?? crash "roc-xlsx bug: a text escape exceeds eight bytes"
			$start = $search
		}
	}
	$xml.append_sublist(bytes, { start: $start, len: len - $start })
}

# Whether `xHHHH` follows the underscore. The closing underscore is not asked
# for: `_x005F` followed by a bell would otherwise be written as
# `_x005F_x0007_`, which Excel reads as `_` and a literal `x0007_`.
starts_excel_escape : List(U8), U64 -> Bool
starts_excel_escape = |bytes, index|
	bytes.get(index) == Ok('x')
		and is_hex_digit(bytes.get(index + 1) ?? 0)
		and is_hex_digit(bytes.get(index + 2) ?? 0)
		and is_hex_digit(bytes.get(index + 3) ?? 0)
		and is_hex_digit(bytes.get(index + 4) ?? 0)

is_hex_digit : U8 -> Bool
is_hex_digit = |b| hex_value(b).is_ok()

# Pack _x00HH_ for a control character.
control_escape_word : U8 -> U64
control_escape_word = |byte| {
	high = hex_digit(byte.shr_zf_wrap(4).to_u32()).to_u64()
	low = hex_digit(byte.bitwise_and(0x0F).to_u32()).to_u64()
	(0x005F_0000_3030_785F.U64).bitwise_or(high.shl_wrap(32)).bitwise_or(low.shl_wrap(40))
}

hex_digit : U32 -> U8
hex_digit = |n|
	if n < 10 {
		'0' + n.to_u8_wrap()
	} else {
		'A' + (n - 10).to_u8_wrap()
	}

cell_text : Str -> Str
cell_text = |text| Str.from_utf8_lossy(write_xml_text([], text))

# Check all reachable control encodings with a nonempty output prefix.
expect {
	List.repeat({}, 32).map_with_index(|_, byte| byte.to_u8_wrap()).all(
		|byte| {
			input = Str.from_utf8_lossy([byte])
			want = if byte == '\t' or byte == '\n' {
				[byte]
			} else {
				['_', 'x', '0', '0', hex_digit(byte.to_u32() // 16), hex_digit(byte.to_u32() % 16), '_']
			}
			write_xml_text("prefix ".to_utf8(), input) == "prefix ".to_utf8().concat(want)
		},
	)
}
expect cell_text("&&<>_x005F\u(7)é\u(FFFE)\u(FFFF)\u(FFFD)") == "&amp;&amp;&lt;&gt;_x005F_x005F_x0007_é_xFFFE__xFFFF_\u(FFFD)"

# Cell values without anything to encode come back as they are
expect cell_text("") == ""
expect cell_text("plain text, tabs\tand\nnewlines\n") == "plain text, tabs\tand\nnewlines\n"
expect cell_text("snake_xylophone") == "snake_xylophone"
expect cell_text("Héllo 世界 🎉") == "Héllo 世界 🎉"
expect cell_text("0123456789abcdef\u(FFFD)<_x0041_&") == "0123456789abcdef\u(FFFD)&lt;_x005F_x0041_&amp;"

# Control characters become Excel's _xHHHH_ sequences
expect cell_text("bell\u(7)") == "bell_x0007_"
expect cell_text("\u(0)") == "_x0000_"
expect cell_text("a\u(1B)[0m") == "a_x001B_[0m"
expect cell_text("\u(1)\u(2)") == "_x0001__x0002_"

# A carriage return is encoded too, as OOXML asks and Excel does
expect cell_text("a\r\nb") == "a_x000D_\nb"

# So do the two non-characters, which are three bytes each
expect cell_text("a\u(FFFE)b") == "a_xFFFE_b"
expect cell_text("\u(FFFF)") == "_xFFFF_"

# A literal _xHHHH in the input is kept literal for Excel, closed or not
expect cell_text("_x0041_") == "_x005F_x0041_"
expect cell_text("see _xBEEF_ here") == "see _x005F_xBEEF_ here"
expect cell_text("_xbeef_") == "_x005F_xbeef_"
expect cell_text("_x0041") == "_x005F_x0041"
expect cell_text("_x0041z") == "_x005F_x0041z"

# Every literal one is kept literal, wherever it stands
expect cell_text("__x0041_") == "__x005F_x0041_"
expect cell_text("_x0041__x0042_") == "_x005F_x0041__x005F_x0042_"
expect cell_text("a_x0041_b_x0042") == "a_x005F_x0041_b_x005F_x0042"

# Text that is already escaped is a literal like any other, and reads back as it was given
expect cell_text("_x005F_x0041_") == "_x005F_x005F_x005F_x0041_"

# The bytes of a character next to one are left whole
expect cell_text("é_x0041_é") == "é_x005F_x0041_é"
expect cell_text("🎉_x0041\u(7)世") == "🎉_x005F_x0041_x0007_世"

# An unclosed one cannot be closed by the encoding of what follows it
expect cell_text("_x005F\u(7)") == "_x005F_x005F_x0007_"
expect cell_text("_x0041\r") == "_x005F_x0041_x000D_"
expect cell_text("_x0041\u(FFFE)") == "_x005F_x0041_xFFFE_"

# Without four hex digits after `_x` there is nothing for Excel to decode
expect cell_text("_x41_") == "_x41_"
expect cell_text("_x004") == "_x004"
expect cell_text("_xZZZZ_") == "_xZZZZ_"
expect cell_text("_X0041_") == "_X0041_"
expect cell_text("ends in _x") == "ends in _x"
expect cell_text("_x") == "_x"
expect cell_text("_x00_x00") == "_x00_x00"

# The text of a part of an archive, for checking what was written.
part_text : List(U8), Str -> Str
part_text = |bytes, name|
	match Archive.open(bytes, 64) {
		Ok(archive) =>
			match archive.extract(name, 16_777_216) {
				Ok(found) => Str.from_utf8_lossy(found.content)
				Err(_) => ""
			}
		Err(_) => ""
	}

## Created cells read back as the values given, sheet by sheet, with dates in date formats.
expect {
	tenth = Xlsx.Number.from_dec(0.1)
	noon = Xlsx.DateTime.from_parts({ year: 2025, month: 2, day: 3, hour: 12 }) ?? crash "a valid date"
	day = Xlsx.DateTime.from_parts({ year: 1900, month: 2, day: 29 }) ?? crash "a valid date"
	bytes = Xlsx.create([
		{ name: "Values", rows: [[Text("  padded\r\n"), Number(95), Number(tenth), Boolean(Bool.True)], [], [Blank, Error(DivZero), Error(NotAvailable), IsoDate("2025-02-03T12:45:00Z")], [DateTime(noon), DateTime(day)]] },
		{ name: "Empty", rows: [] },
	])?
	workbook = Xlsx.open(bytes, {})?
	rows = workbook.sheet("Values")?.read_rows()?
	values = rows.map(|row| (row.number, row.cells.map(|cell| (cell.column, cell.value))))
	formats = rows.last()?.cells.map(|cell| cell.style.number_format())
	values == [
		(1, [(1, Text("  padded\r\n")), (2, Number(Xlsx.Number.("95"))), (3, Number(tenth)), (4, Boolean(Bool.True))]),
		(3, [(2, Error(DivZero)), (3, Error(NotAvailable)), (4, IsoDate("2025-02-03T12:45:00Z"))]),
		(4, [(1, DateTime(noon)), (2, DateTime(day))]),
	]
		and formats == [Code("yyyy-mm-dd hh:mm:ss"), Code("yyyy-mm-dd")]
		and workbook.sheets().map(|sheet| sheet.name()) == ["Values", "Empty"]
		and workbook.sheet("Empty")?.read_rows()? == []
}

## Row numbers retain decimal order and their exact length in cell references.
expect {
	boundaries = [1, 9, 10, 11, 99, 100, 101, 999, 1_000, 9_999, 10_000, 99_999, 100_000, 999_999, 1_000_000, Coordinate.max_row]
	boundaries.all(|row| append_row_number("XFD".to_utf8(), pack_row_number(row)).append('"') == "XFD${row.to_str()}\"".to_utf8())
}

## An out-of-grid blank is skipped, and a value beyond the grid reports the row error first.
expect {
	rows = List.repeat([], Coordinate.max_row.to_u64() - 1).append([Number(2)])
	written = created_worksheet("Sparse", rows.append([Blank]))?
	text = Str.from_utf8_lossy(written)
	beyond_grid = created_worksheet("Sparse", rows.append([IsoDate("invalid")]))
	text.contains("<row r=\"1048576\"><c r=\"A1048576\"><v>2.0</v></c></row></sheetData>")
		and beyond_grid == Err(UnwritableRow({ sheet: "Sparse", number: 1_048_577, reason: Number }))
}

## Sheet names follow Excel's rules, and the grid and text follow its limits.
expect {
	named = |name| Xlsx.create([{ name, rows: [] }]).map_ok(|_| {})
	invalid = |name, problem| named(name) == Err(InvalidSheetName({ name, problem }))
	long_text = Str.repeat("é", 32_767)
	Xlsx.create([]).map_ok(|_| {}) == Err(NoSheets)
		and invalid("", Empty)
		and invalid(Str.repeat("a", 32), TooLong)
		and named(Str.repeat("😀", 15)).is_ok()
		and invalid(Str.repeat("😀", 16), TooLong)
		and invalid("a/b", ForbiddenCharacter("/"))
		and invalid("tab\t", ForbiddenCharacter("\t"))
		and invalid("del\u(7F)", ForbiddenCharacter("\u(7F)"))
		and invalid("next line\u(85)", ForbiddenCharacter("\u(85)"))
		and named("é\u(A0)ß").is_ok()
		and invalid("'quoted", EdgeApostrophe)
		and invalid("HISTORY", Reserved)
		and named("it's").is_ok()
		and Xlsx.create([{ name: "Data", rows: [] }, { name: "DATA", rows: [] }]).map_ok(|_| {}) == Err(DuplicateSheetName("DATA"))
		and Xlsx.create([{ name: "Data", rows: [[IsoDate("2025-02-30")]] }, { name: "DATA", rows: [] }]).map_ok(|_| {}) == Err(DuplicateSheetName("DATA"))
		and Xlsx.create([{ name: "S", rows: [List.repeat(Blank, 16_384).append(Number(1))] }]).map_ok(|_| {}) == Err(UnwritableCell({ sheet: "S", row: 1, column: 16_385, reason: Column }))
		and Xlsx.create([{ name: "S", rows: [List.repeat(Blank, 16_384).append(Blank)] }]).is_ok()
		and Xlsx.create([{ name: "S", rows: [[Text(long_text)]] }]).is_ok()
		and Xlsx.create([{ name: "S", rows: [[Text(long_text.concat("é"))]] }]).map_ok(|_| {}) == Err(UnwritableCell({ sheet: "S", row: 1, column: 1, reason: TextTooLong }))
		and Xlsx.create([{ name: "S", rows: [[IsoDate("2025-02-30")]] }]).map_ok(|_| {}) == Err(UnwritableCell({ sheet: "S", row: 1, column: 1, reason: IsoDate }))
}

# Row errors still take precedence over a name the XML renderer cannot write.
expect ["\u(FFFE)", "\u(FFFF)"].all(
	|title| {
		created = Xlsx.create([{ name: "Rows", rows: [[IsoDate("2025-02-30")]] }, { name: title, rows: [] }])
		created.map_ok(|_| {}) == Err(UnwritableCell({ sheet: "Rows", row: 1, column: 1, reason: IsoDate }))
	},
)

## Formula text round-trips, escapes included; error codes are read as escaped, and written only as ECMA-376 defines them.
expect {
	cell = |column, value, formula| { column, value, formula, style: { xf: 0, format: Code("General") } }
	workbook = Xlsx.open(Xlsx.create([{ name: "S", rows: [[Text("x")]] }])?, {})?
	rows = [{ number: 1, cells: [cell(1, Error(DivZero), Formula("a\u(1)b")), cell(2, Text("t"), Formula("x\r\ny")), cell(3, Blank, Formula("_x0041_"))] }]
	edited = workbook.sheet("S")?.with_rows(rows)?
	written = |code| Xlsx.create([{ name: "S", rows: [[Error(Other(code))]] }]).map_ok(|_| {})
	read = test_sheet("<s:row><s:c t='e'><s:v>#BAD_x0007_</s:v></s:c></s:row>")?
	Xlsx.open(edited.to_bytes(), {})?.sheet("S")?.read_rows()? == rows
		and read.first()?.cells.map(|c| c.value) == [Error(Other("#BAD\u(7)"))]
		and ["", "#SPILL!", "#CALC!", "#N/A"].all(|code| written(code) == Err(UnwritableCell({ sheet: "S", row: 1, column: 1, reason: ErrorCode })))
}

## ISO dates are dates, or dates and times with optional seconds, fraction and zone.
expect {
	valid = ["2025-02-03", "2024-02-29", "2025-02-03T12:45", "2025-02-03T12:45:00", "2025-02-03T12:45:00.125", "2025-02-03T23:59:59Z", "2025-02-03T00:00:00+05:30"]
	invalid = ["2025-2-03", "2023-02-29", "2025-02-03T24:00", "2025-02-03T12", "2025-02-03T12:45:00.", "2025-02-03 12:45", "2025-02-03T12:45:00+5", "x2025-02-03", ""]
	valid.all(is_iso_date) and invalid.all(|text| !is_iso_date(text))
}

## The same input gives the same bytes, so output can be cached or compared.
expect {
	sheets = [{ name: "A", rows: [[Text("x"), Number(1)], [Text("bell\u(7)"), Text("_x0041_")]] }]
	Xlsx.create(sheets) == Xlsx.create(sheets)
}

## Text XML cannot express is written as Excel's escapes, and is read back as given.
expect {
	texts = ["bell\u(7)", "\u(0)\u(1B)\u(FFFE)\u(FFFF)", "a\r\nb", "_x0041_", "<&>\"'", "Héllo 世界 🎉"]
	bytes = Xlsx.create([{ name: "S", rows: [texts.map(|text| Text(text))] }])?
	sheet = part_text(bytes, "xl/worksheets/sheet1.xml")
	read = Xlsx.open(bytes, {})?.sheet("S")?.read_rows()?
	sheet.contains(">bell_x0007_</t>")
		and sheet.contains("_x005F_x0041_")
		and sheet.contains("&lt;&amp;&gt;")
		and read.first()?.cells.map(|cell| cell.value) == texts.map(|text| Text(text))
}

## A number read with a leading plus sign, which Excel refuses, is written without it.
expect {
	signed = Xlsx.Number.from_str("+.5E1") ? |_| InvalidNumber
	bytes = Xlsx.create([{ name: "S", rows: [[Number(signed)]] }])?
	read = Xlsx.open(bytes, {})?.sheet("S")?.read_rows()?
	part_text(bytes, "xl/worksheets/sheet1.xml").contains("<v>.5E1</v>") and read.first()?.cells.map(|cell| cell.value) == [Number(signed)]
}

## The row writer keeps prefixes, attributes, and formula and text escaping.
expect {
	cells = [
		{ column: 1, value: Text("bell\u(7)\u(FFFE)"), formula: Constant, style: { xf: 0, format: Code("General") } },
		{ column: 3, value: Text("cached"), formula: SharedFormula({ group: 2, role: Source({ text: "A1&\"<\"", range: "C1:C2" }) }), style: { xf: 1, format: Code("0") } },
		{ column: 4, value: Blank, formula: DataTableFormula({ range: "D1:E2", input: RowAndColumn({ row: Cell("A1"), column: Deleted("B1") }) }), style: { xf: 0, format: Code("General") } },
	]
	attributes = Dict.single(1.U32, [("ht", "1&2\t3\n4\r5\"")])
	written = sheet_data([], "x:", [{ number: 1, cells }], Date1900, attributes, Dict.empty())
	Str.from_utf8(written) == Ok("<x:sheetData><x:row r=\"1\" ht=\"1&amp;2&#9;3&#10;4&#13;5&quot;\"><x:c r=\"A1\" t=\"inlineStr\"><x:is><x:t xml:space=\"preserve\">bell_x0007__xFFFE_</x:t></x:is></x:c><x:c r=\"C1\" s=\"1\" t=\"str\"><x:f t=\"shared\" ref=\"C1:C2\" si=\"2\">A1&amp;\"&lt;\"</x:f><x:v>cached</x:v></x:c><x:c r=\"D1\"><x:f t=\"dataTable\" ref=\"D1:E2\" dt2D=\"1\" r1=\"A1\" r2=\"B1\" del2=\"1\"></x:f></x:c></x:row></x:sheetData>")
}

# A workbook to edit: a calculation chain, a dimension, a row height and
# column widths outside the grid, with prefixed spreadsheet elements.
edit_fixture : Str -> List(U8)
edit_fixture = |workbook_children| {
	office = office_rel_ns
	namespace = sheet_ns
	Archive.create([
		{ path: "[Content_Types].xml", content: "<Types xmlns='http://schemas.openxmlformats.org/package/2006/content-types'><Override PartName='/calc.xml' ContentType='application/vnd.openxmlformats-officedocument.spreadsheetml.calcChain+xml'/><Override PartName='/book.xml' ContentType='x'/></Types>".to_utf8() },
		{ path: "_rels/.rels", content: "<Relationships xmlns='${relationships_ns}'><Relationship Id='r1' Type='${office}/officeDocument' Target='book.xml'/></Relationships>".to_utf8() },
		{ path: "book.xml", content: "<x:workbook xmlns:x='${namespace}' xmlns:r='${office}'>${workbook_children}</x:workbook>".to_utf8() },
		{ path: "_rels/book.xml.rels", content: "<Relationships xmlns='${relationships_ns}'><Relationship Id='s' Type='${office}/worksheet' Target='s.xml'/><Relationship Id='c' Type='${office}/calcChain' Target='calc.xml'/></Relationships>".to_utf8() },
		{ path: "calc.xml", content: "<calcChain xmlns='${namespace}'><c r='B1' i='1'/></calcChain>".to_utf8() },
		{ path: "s.xml", content: "<x:worksheet xmlns:x='${namespace}' xmlns:e='urn:e'><x:dimension ref='A1:B2'/><x:cols><x:col min='1' max='1' width='20'/></x:cols><x:sheetData><x:row r='1' spans='1:2' ht='30' e:custom='k&amp;'><x:c r='A1' t='inlineStr'><x:is><x:t>old</x:t></x:is></x:c><x:c r='B1'><x:f>A1</x:f><x:v>1</x:v></x:c></x:row><x:row r='2'><x:c r='A2'><x:v>2</x:v></x:c></x:row></x:sheetData><x:mergeCells count='1'><x:mergeCell ref='A1:B1'/></x:mergeCells></x:worksheet>".to_utf8() },
	])
}

## Workbook date settings retain their order and markup compatibility rules.
expect {
	sheets = "<x:sheets><x:sheet name='S' r:id='s'/></x:sheets>"
	system = |body| open_parts(edit_fixture(body), {}).map_ok(|opened| opened.context.system)
	wrapped = alternate("<x:workbookPr date1904='0'/>", "<x:workbookPr date1904='true'/>")
	system("<x:workbookPr date1904='0'/>".concat(sheets).concat("<x:workbookPr date1904='1'/>")) == Ok(Date1904)
		and system(wrapped.concat(sheets)) == Ok(Date1904)
		and system("<x:sheets><x:workbookPr date1904='1'/><x:sheet name='S' r:id='s'/></x:sheets>") == Ok(Date1900)
		and system("<x:sheets><x:sheet r:id='s'/></x:sheets><x:workbookPr><x:broken></x:workbookPr>") == Err(InvalidSheet({ part: "book.xml", problem: MissingName }))
}

## An edit replaces the rows, keeping the rest of the worksheet and each row's attributes.
expect {
	workbook = Xlsx.open(edit_fixture("<x:sheets><x:sheet name='S' r:id='s'/></x:sheets>"), {})?
	sheet = workbook.sheet("S")?
	rows = sheet.read_rows()?
	row = rows.first()?
	cell = row.cells.first()?
	edited = sheet.with_rows([{ ..row, cells: [{ ..cell, value: Text("new") }, { column: 3, value: Number(7), formula: Formula("A1*2"), style: cell.style }] }])?
	saved = edited.to_bytes()
	text = part_text(saved, "s.xml")
	reopened = Xlsx.open(saved, {})?
	reread = reopened.sheet("S")?.read_rows()?
	reread.map(|r| (r.number, r.cells.map(|c| (c.column, c.value, c.formula)))) == [(1, [(1, Text("new"), Constant), (3, Number(Xlsx.Number.("7")), Formula("A1*2"))])]
		and edited.sheet("S")?.read_rows()? == reread
		and text.starts_with("<x:worksheet xmlns:x='${sheet_ns}' xmlns:e='urn:e'><x:cols><x:col min='1' max='1' width='20'/></x:cols><x:sheetData><x:row r=\"1\" ht=\"30\" e:custom=\"k&amp;\">")
		and text.ends_with("</x:sheetData><x:mergeCells count='1'><x:mergeCell ref='A1:B1'/></x:mergeCells></x:worksheet>")
}

## A cell written back unchanged keeps its metadata attributes; a changed one drops them.
expect {
	office = office_rel_ns
	namespace = sheet_ns
	sheet = "<worksheet xmlns='${namespace}' xmlns:x='urn:x'><sheetData><row r='1'><c r='A1' cm='1'><f t='array' ref='A1:A2'>B1:B2</f><v>1</v></c><c r='B1' vm='2' x:k='v'><v>5</v></c><c r='C1' ph='1' t='inlineStr'><is><t>a</t></is></c></row></sheetData></worksheet>"
	parts = [
		{ path: "[Content_Types].xml", content: "<Types xmlns='http://schemas.openxmlformats.org/package/2006/content-types'/>".to_utf8() },
		{ path: "_rels/.rels", content: "<Relationships xmlns='${relationships_ns}'><Relationship Id='r1' Type='${office}/officeDocument' Target='book.xml'/></Relationships>".to_utf8() },
		{ path: "book.xml", content: "<workbook xmlns='${namespace}' xmlns:r='${office}'><sheets><sheet name='S' r:id='s'/></sheets></workbook>".to_utf8() },
		{ path: "_rels/book.xml.rels", content: "<Relationships xmlns='${relationships_ns}'><Relationship Id='s' Type='${office}/worksheet' Target='s.xml'/></Relationships>".to_utf8() },
		{ path: "s.xml", content: sheet.to_utf8() },
	]
	workbook = Xlsx.open(Archive.create(parts), {})?
	data = workbook.sheet("S")?
	rows = data.read_rows()?
	row = rows.first()?
	same = part_text(data.with_rows(rows)?.to_bytes(), "s.xml")
	changed_cells = row.cells.map(|cell| if (cell.column == 2) { ..cell, value: Number(Xlsx.Number.("6")) } else cell)
	changed = part_text(data.with_rows([{ ..row, cells: changed_cells }])?.to_bytes(), "s.xml")
	same.contains("<c r=\"A1\" cm=\"1\">")
		and same.contains("<c r=\"B1\" vm=\"2\" x:k=\"v\">")
		and same.contains("<c r=\"C1\" t=\"inlineStr\" ph=\"1\">")
		and changed.contains("<c r=\"A1\" cm=\"1\">")
		and changed.contains("<c r=\"B1\"><v>6</v></c>")
}

## Reading rows and writing them back keeps every cell.
expect {
	workbook = Xlsx.open(edit_fixture("<x:sheets><x:sheet name='S' r:id='s'/></x:sheets>"), {})?
	sheet = workbook.sheet("S")?
	rows = sheet.read_rows()?
	edited = sheet.with_rows(rows)?
	Xlsx.open(edited.to_bytes(), {})?.sheet("S")?.read_rows()? == rows
}

## An edit drops the calculation chain and asks for recalculation on load.
expect {
	children = "<x:workbookPr/><x:sheets><x:sheet name='S' r:id='s'/></x:sheets><x:definedNames/><x:oleSize ref='A1'/>"
	workbook = Xlsx.open(edit_fixture(children), {})?
	saved = workbook.sheet("S")?.with_rows([])?.to_bytes()
	archive = Archive.open(saved, 64)?
	part_text(saved, "book.xml") == "<x:workbook xmlns:x='${sheet_ns}' xmlns:r='${office_rel_ns}'><x:workbookPr/><x:sheets><x:sheet name='S' r:id='s'/></x:sheets><x:definedNames/><x:calcPr fullCalcOnLoad=\"1\"/><x:oleSize ref='A1'/></x:workbook>"
		and archive.part_name("calc.xml") == Err(MissingPart("calc.xml"))
		and !part_text(saved, "_rels/book.xml.rels").contains("calcChain")
		and !part_text(saved, "[Content_Types].xml").contains("calc.xml")
		and part_text(saved, "[Content_Types].xml").contains("/book.xml")
}

## An existing calcPr gains or corrects the flag, and a second edit changes nothing more.
expect {
	opened = |children| Xlsx.open(edit_fixture("<x:sheets><x:sheet name='S' r:id='s'/></x:sheets>${children}"), {})
	book = |children| {
		workbook = opened(children)?
		once = workbook.sheet("S")?.with_rows([])?
		twice = once.sheet("S")?.with_rows([])?
		Ok((part_text(once.to_bytes(), "book.xml"), part_text(twice.to_bytes(), "book.xml")))
	}
	prefix = "<x:workbook xmlns:x='${sheet_ns}' xmlns:r='${office_rel_ns}'><x:sheets><x:sheet name='S' r:id='s'/></x:sheets>"
	book("<x:calcPr calcId='1'/>") == Ok(("${prefix}<x:calcPr fullCalcOnLoad=\"1\" calcId='1'/></x:workbook>", "${prefix}<x:calcPr fullCalcOnLoad=\"1\" calcId='1'/></x:workbook>"))
		and book("<x:calcPr fullCalcOnLoad='false'></x:calcPr>") == Ok(("${prefix}<x:calcPr fullCalcOnLoad=\"1\"></x:calcPr></x:workbook>", "${prefix}<x:calcPr fullCalcOnLoad=\"1\"></x:calcPr></x:workbook>"))
}

## Rows for an edit are checked as the file format and Excel require.
expect {
	workbook = Xlsx.open(edit_fixture("<x:sheets><x:sheet name='S' r:id='s'/></x:sheets>"), {})?
	sheet = workbook.sheet("S")?
	style = sheet.read_rows()?.first()?.cells.first()?.style
	cell = |column, value| { column, value, formula: Constant, style }
	attempt = |rows| sheet.with_rows(rows).map_ok(|_| {})
	invalid_cell = |row, column, reason| Err(UnwritableCell({ sheet: "S", row, column, reason }))
	attempt([{ number: 0, cells: [] }]) == Err(UnwritableRow({ sheet: "S", number: 0, reason: Number }))
		and attempt([{ number: 2, cells: [] }, { number: 2, cells: [] }]) == Err(UnwritableRow({ sheet: "S", number: 2, reason: Order }))
		and attempt([{ number: 1, cells: [cell(2, Blank), cell(1, Blank)] }]) == invalid_cell(1, 1, Order)
		and attempt([{ number: 1, cells: [cell(16_385, Blank)] }]) == invalid_cell(1, 16_385, Column)
		and attempt([{ number: 1, cells: [{ column: 1, value: Blank, formula: Constant, style: { xf: 1, format: Code("General") } }] }]) == invalid_cell(1, 1, Style)
		and attempt([{ number: 1, cells: [{ column: 1, value: Blank, formula: ArrayFormula({ text: "1", range: "A1:" }), style }] }]) == invalid_cell(1, 1, Formula)
}

## Dates are written in the workbook's own date system.
expect {
	date = Xlsx.DateTime.from_parts({ year: 2000, month: 1, day: 1 }) ?? crash "a valid date"
	workbook = Xlsx.open(edit_fixture("<x:workbookPr date1904='1'/><x:sheets><x:sheet name='S' r:id='s'/></x:sheets>"), {})?
	saved = workbook.sheet("S")?.with_rows([{ number: 1, cells: [{ column: 1, value: DateTime(date), formula: Constant, style: { xf: 0, format: Code("General") } }] }])?.to_bytes()
	part_text(saved, "s.xml").contains("<x:c r=\"A1\"><x:v>35064</x:v></x:c>")
}

## Read xml:space directly from the resolved attributes on each text run.
expect {
	text = "<sst xmlns='${sheet_ns}' xmlns:x='urn:other'><si><t> one </t></si><si><t xml:space='preserve'> two </t></si><si><r><t xml:space='preserve'> left </t></r><r><t xml:space='default'> right </t></r></si><si><t x:space='preserve' space='preserve'> three </t></si></sst>"
	read_shared_strings({ path: "shared.xml", text }, {}) == Ok(["one", " two ", " left right", "three"])
}

## Duplicate written or expanded attribute names still fail before a run.
expect {
	duplicate = |attributes| {
		text = "<sst xmlns='${sheet_ns}' xmlns:p='urn:other' xmlns:q='urn:other'><si><t ${attributes}> a </t></si></sst>"
		match read_shared_strings({ path: "shared.xml", text }, {}) {
			Err(InvalidXml(error)) => error.problem.contains("duplicate attribute")
			_ => Bool.False
		}
	}
	duplicate("xml:space='preserve' xml:space='default'")
		and duplicate("xml:space='preserve' p:space='first' q:space='second'")
}

## The reserved capacity is advisory, including incomplete and foreign hints.
expect {
	text = Str.join_with(List.repeat("<si><t>example text 0123456789</t></si>", 1200), "")
	attrs = ["", " uniqueCount='0'", " uniqueCount='1024'", " uniqueCount='1200'", " uniqueCount='50000000'", " uniqueCount='bad'", " p:uniqueCount='1200'"]
	expected = Ok(List.repeat("example text 0123456789", 1200))
	attrs.all(
		|hint| {
			part = { path: "shared.xml", text: "<sst xmlns='${sheet_ns}' xmlns:p='urn:hint'${hint}>${text}</sst>" }
			read_shared_strings(part, {}) == expected
		},
	)
}
