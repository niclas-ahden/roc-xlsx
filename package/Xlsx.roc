## Read, save and create XLSX spreadsheets.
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
## saved = workbook.to_bytes()
## created = Xlsx.create({ headers: ["Name", "Score"], rows: [["Alice", "95"]] })
## ```
##
## Rows and columns are one-based, and only rows and cells present in the
## file are read, so gaps stay sparse. Saving copies every part of the
## original package unchanged, including the styles, charts and other
## workbook data outside the row model.
import parser.Xml
import parser.XmlNs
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
	## file has one. A date stored as an Excel serial, which is how Excel
	## stores dates, is a number; only a cell typed as a date holds an ISO
	## 8601 string.
	Value : [Blank, Text(Str), Number(Number), Boolean(Bool), Error(CellError), IsoDate(Str)]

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
	}

	## An error value Excel shows in a cell. `Other` holds error codes
	## outside the classic set, such as `#SPILL!`, as spelled.
	CellError : [Null, DivZero, BadValue, BadRef, BadName, BadNum, NotAvailable, Other(Str)]

	## What a cell stores to compute its value.
	##
	## - A shared formula is written once, in its group's `Source` cell with
	##   the range the group covers; every other cell of the group is a
	##   `Member` that Excel computes by shifting the source's references.
	## - An array formula's text is in the top-left cell of its range.
	## - A data table's cells take their inputs from one or two cells.
	##
	## Calculation hints such as `ca` are not reported.
	Formula : [
		Constant,
		Formula(Str),
		SharedFormula({ group : U32, role : [Source({ text : Str, range : Str }), Member] }),
		ArrayFormula({ text : Str, range : Str }),
		DataTableFormula({ range : Str, input : [Row(Str), Column(Str), RowAndColumn({ row : Str, column : Str })] }),
	]

	## A cell's formatting, as an index into the workbook's cell formats.
	## Cells without one use the first format, index 0.
	Style :: U32.{

		## The index of the cell's format in the stylesheet's `cellXfs`.
		xf_index : Style -> U32
		xf_index = |Style.(index)| index

		is_eq : Style, Style -> Bool
		is_eq = |Style.(a), Style.(b)| a == b
	}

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
		UnsupportedWorksheetMarkup({ part : Str, container : [Worksheet, SheetData, Row(U32), Cell(Str)] }),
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

	## An indexed archive. Worksheet parts are extracted only when requested.
	Workbook :: {
		archive : Archive,
		worksheets : List(SheetEntry),
		strings : List(Str),
		limits : Limits,
		date_system : [Date1900, Date1904],
	}.{

		## The worksheets, in workbook order. Chartsheets, dialog sheets and
		## macro sheets are not listed.
		sheets : Workbook -> List(Sheet)
		sheets = |workbook| workbook.worksheets.map_with_index(|entry, index| { workbook, index, entry })

		## The worksheet with this name. Names are compared as Excel compares
		## them, without regard to case; ASCII letters are folded.
		sheet : Workbook, Str -> Try(Sheet, [SheetNotFound(Str)])
		sheet = |workbook, name| {
			key = Archive.ascii_lowercase(name)
			index = workbook.worksheets.find_first_index(|entry| Archive.ascii_lowercase(entry.name) == key) ? |_| SheetNotFound(name)
			entry = workbook.worksheets.get(index) ? |_| SheetNotFound(name)
			Ok({ workbook, index, entry })
		}

		## The workbook's epoch for serial dates.
		date_system : Workbook -> [Date1900, Date1904]
		date_system = |workbook| workbook.date_system

		## Save the workbook as XLSX bytes. Every part keeps its name and its
		## compressed payload; the ZIP headers and directory are written
		## afresh. Opening checked that each entry can be copied, so saving
		## cannot fail.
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
		## A data-bearing position containing AlternateContent returns
		## UnsupportedWorksheetMarkup because this reader does not select
		## branches. Strings may share the sheet's inflated buffer. Call
		## `Str.release_excess_capacity` on an individual string to keep it
		## without retaining that buffer.
		rows : Sheet -> Iter(Try(Row, RowsError))
		rows = |sheet| {
			workbook = sheet.workbook
			Iter.custom(
				Unopened,
				Err(Unknown),
				|state|
					match state {
						Unopened =>
							match read_part(workbook.archive, workbook.limits, sheet.entry.part, MaxWorksheetBytes) {
								Ok(part) =>
									match walker(part, workbook.limits, Spreadsheet, ["worksheet", "sheetData", "row"], WorksheetGrid) {
										Ok(start) => next_row(workbook.strings, start, 0)
										Err(failure) => Ok((Err(rows_error(failure)), Ended))
									}
								Err(failure) => Ok((Err(rows_error(failure)), Ended))
							}
						Reading({ walker: current, previous }) => next_row(workbook.strings, current, previous)
						Ended => Err(NoMore)
					},
			)
		}

		## Collect the worksheet's rows, stopping at the first failure.
		read_rows : Sheet -> Try(List(Row), RowsError)
		read_rows = |sheet| {
			var $rows = []
			for result in sheet.rows() {
				$rows = $rows.append(result?)
			}
			Ok($rows)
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
			Ok({ archive, worksheets, strings, date_system }) => Ok({ archive, worksheets, strings, limits, date_system })
			Err(failure) => Err(open_error(failure))
		}

	## The A1 name of a one-based row and column: row 7 of column 2 is `B7`.
	cell_reference : { row : U32, column : U32 } -> Str
	cell_reference = |coordinate| Coordinate.reference(coordinate)

	## Create an XLSX file from headers and data rows.
	##
	## Returns the XLSX file as a byte array that can be written to disk
	## or served on the fly. The spreadsheet will have a single sheet
	## named "Sheet1" with the headers in the first row and data in
	## subsequent rows.
	##
	## ```roc
	## bytes = Xlsx.create({ headers: ["A", "B"], rows: [["1", "2"]] })
	## Path.write_bytes!(Path.utf8("output.xlsx"), bytes)?
	## ```
	##
	## ## Cell values
	##
	## The writer encodes the supplied text without truncating it.
	##
	## - Leading and trailing whitespace and line endings are kept, carriage
	##   returns included.
	## - Characters XML cannot express (control characters other than tab and
	##   newline, and U+FFFE and U+FFFF) are written the way Excel writes
	##   them, as `_xHHHH_`, which Excel decodes on load.
	##   Other readers show the sequence literally.
	##
	## ## Limitations
	##
	## - All cells are stored as strings (no number or date formatting)
	## - No styling, formulas, or multiple sheets
	## - Excel opens at most 1,048,576 rows and 16,384 columns per sheet
	## - Excel limits cell text to 32,767 characters and 253 line feeds
	create : { headers : List(Str), rows : List(List(Str)) } -> List(U8)
	create = |{ headers, rows }| {
		# Generate all XML files
		sheet = generate_sheet(headers, rows)

		# Create ZIP entries
		entries = [
			{ path: "[Content_Types].xml", content: content_types_xml.to_utf8() },
			{ path: "_rels/.rels", content: rels_xml.to_utf8() },
			{ path: "xl/workbook.xml", content: workbook_xml.to_utf8() },
			{ path: "xl/_rels/workbook.xml.rels", content: workbook_rels_xml.to_utf8() },
			{ path: "xl/worksheets/sheet1.xml", content: sheet.to_utf8() },
		]

		Archive.create(entries)
	}
}

# A worksheet listed by the workbook, with the name of its part.
SheetEntry : { name : Str, part : Str, visibility : [Visible, Hidden, VeryHidden] }

Part : { path : Str, text : Str }

open_parts : List(U8), Xlsx.Limits -> Try({ archive : Archive, worksheets : List(SheetEntry), strings : List(Str), date_system : [Date1900, Date1904] }, Failure)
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
	listed = fold_elements(
		workbook_part,
		limits,
		Spreadsheet,
		["workbook", "sheets", "sheet"],
		AnyContainers,
		{ sheets: [], names: Set.empty() },
		|state, element| {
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
				Ok(sheet) => Ok({ sheets: state.sheets.append(sheet), names })
				Err(_) => Ok({ sheets: state.sheets, names })
			}
		},
	)?
	worksheets = listed.sheets
	date_system = fold_elements(
		workbook_part,
		limits,
		Spreadsheet,
		["workbook", "workbookPr"],
		AnyContainers,
		Date1900,
		|_, element| {
			date1904 = trim_xml_space(attribute(element.attributes, "date1904") ?? "0")
			Ok(if (date1904 == "true" or date1904 == "1") Date1904 else Date1900)
		},
	)?
	strings = match relation_by_type(workbook_rels.path, relationships, "sharedStrings")? {
		Ok(rel) => {
			path = resolve_target(workbook_part.path, rel)?
			part = read_part(source, limits, path, MaxSharedStringsBytes)?
			read_shared_strings(part, limits)?
		}
		Err(_) => []
	}
	Ok({ archive: source, worksheets, strings, date_system })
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

in_family : XmlNs.Name, NamespaceFamily -> Bool
in_family = |name, family|
	match family {
		Spreadsheet => name.namespace == Uri(sheet_ns) or name.namespace == Uri(strict_sheet_ns)
		Relationships => name.namespace == Uri(relationships_ns)
	}

is_sheet_name : XmlNs.Name, Str -> Bool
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
		(Ok(0xFF), Ok(0xFE)) => decode_utf16(bytes, LittleEndian)
		(Ok(0xFE), Ok(0xFF)) => decode_utf16(bytes, BigEndian)
		_ => Str.from_utf8(bytes).map_err(|_| InvalidEncoding)
	}
}

decode_utf16 : List(U8), [LittleEndian, BigEndian] -> Try(Str, [InvalidEncoding])
decode_utf16 = |bytes, endian| {
	if bytes.len() % 2 == 1 {
		return Err(InvalidEncoding)
	}
	unit_at = |index| {
		first = (bytes.get(index) ?? 0).to_u32()
		second = (bytes.get(index + 1) ?? 0).to_u32()
		match endian {
			LittleEndian => second * 256 + first
			BigEndian => first * 256 + second
		}
	}
	var $out = List.with_capacity(bytes.len())
	var $index = 2.U64
	while $index < bytes.len() {
		unit = unit_at($index)
		$index = $index + 2
		if is_high_surrogate(unit) {
			if $index == bytes.len() {
				return Err(InvalidEncoding)
			}
			low = unit_at($index)
			if !is_low_surrogate(low) {
				return Err(InvalidEncoding)
			}
			$out = append_code($out, surrogate_scalar(unit, low))
			$index = $index + 2
		} else if is_low_surrogate(unit) {
			return Err(InvalidEncoding)
		} else {
			$out = append_code($out, unit)
		}
	}
	Ok(Str.from_utf8_lossy($out))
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
	InvalidContainer({ part : Str, name : Str, reason : [Missing, Duplicate] }),
	UnsupportedWorksheetMarkup({ part : Str, container : [Worksheet, SheetData, Row(U32), Cell(Str)] }),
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
		DuplicatePart(_) | MissingPart(_) | InvalidPartTarget(_) | MissingWorkbook | MissingRelationship(_) | InvalidRelationship(_) | DuplicateRelationship(_) | DuplicateRelationshipType(_) | InvalidSheet(_) =>
			crash "roc-xlsx bug: reading worksheet rows reported a metadata error"
	}

# XML reader failures, located in the part being read.
xml_failure : Str, XmlNs.ReadError -> Failure
xml_failure = |part, error|
	match error {
		InvalidXml({ line, column, message }) => InvalidXml({ part, line, column, problem: message })
		InvalidNamespace({ problem, line, column }) => InvalidXml({ part, line, column, problem: namespace_message(problem) })
		LimitExceeded({ limit, max, .. }) => {
			which = match limit {
				Depth => MaxXmlDepth
				Elements => MaxXmlElements
				Attributes => MaxXmlAttributes
			}
			LimitExceeded({ limit: which, max, at: Part(part) })
		}
	}

namespace_message : XmlNs.Problem -> Str
namespace_message = |problem|
	match problem {
		UndeclaredPrefix(prefix) => "undeclared namespace prefix ${prefix}"
		ReservedPrefix(prefix) => "reserved namespace prefix ${prefix}"
		ReservedNamespace(uri) => "reserved namespace ${uri}"
		EmptyNamespace(prefix) => "empty namespace for prefix ${prefix}"
		NotAQName(name) => "not a qualified name: ${name}"
		DuplicateAttribute(name) => "duplicate attribute ${name.local}"
	}

attribute : List(XmlNs.Attribute), Str -> Try(Str, [Missing])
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
			id = attribute(element.attributes, "Id") ? |_| InvalidRelationship({ part: part.path, problem: MissingId })
			kind = attribute(element.attributes, "Type") ? |_| InvalidRelationship({ part: part.path, problem: MissingType(id) })
			target = attribute(element.attributes, "Target") ? |_| InvalidRelationship({ part: part.path, problem: MissingTarget(id) })
			mode = attribute(element.attributes, "TargetMode") ?? "Internal"
			if relationships.contains(id) {
				return Err(DuplicateRelationship({ part: part.path, id }))
			}
			Ok(relationships.insert(id, { kind, target, mode }))
		},
	)

is_relationship_type : Relationship, Str -> Bool
is_relationship_type = |rel, local|
	rel.kind == "${office_rel_ns}/${local}" or rel.kind == "${strict_office_rel_ns}/${local}"

relation_by_type : Str, Dict(Str, Relationship), Str -> Try(Try(Relationship, [Missing]), Failure)
relation_by_type = |path, relationships, kind| {
	var $found = Err(Missing)
	for rel in relationships.values() {
		if is_relationship_type(rel, kind) {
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
	components = path.drop_prefix("/").split_on("/")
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
		and ["http:q.xml", "//xl/q.xml", "sheets//q.xml", "sheets/.", "sheets/x/..", "../../q.xml"].all(rejects)
}

read_sheet : Str, Dict(Str, Relationship), Archive, ElementData -> Try(Try(SheetEntry, [NotWorksheet(Str)]), Failure)
read_sheet = |path, relationships, source, element| {
	raw_name = attribute(element.attributes, "name") ? |_| InvalidSheet({ part: path, problem: MissingName })
	name = decode_xstring(raw_name)
	rel_attr = element.attributes.find_first(|item| item.name.local == "id" and (item.name.namespace == Uri(office_rel_ns) or item.name.namespace == Uri(strict_office_rel_ns))) ? |_| InvalidSheet({ part: path, problem: MissingRelationshipId(name) })
	rel = relationships.get(rel_attr.value) ? |_| MissingRelationship({ part: path, id: rel_attr.value })
	if !is_relationship_type(rel, "worksheet") {
		return Ok(Err(NotWorksheet(name)))
	}
	resolved = resolve_target(path, rel)?
	part = source.part_name(resolved)?
	state = attribute(element.attributes, "state") ?? "visible"
	visibility = match state {
		"visible" => Visible
		"hidden" => Hidden
		"veryHidden" => VeryHidden
		_ => return Err(InvalidSheet({ part: path, problem: InvalidState({ name, state }) }))
	}
	Ok(Ok({ name, part, visibility }))
}

# Match a path from the document root, handing only each selected subtree to
# the caller. Rows and shared strings are parsed one at a time. XmlNs.element
# reuses the bindings in scope for subtrees without their own declarations.
ElementData : {
	name : XmlNs.Name,
	bindings : List(XmlNs.Binding),
	attributes : List(XmlNs.Attribute),
	children : List(XmlNs.Node),
}

# A resumable walk over the elements at the end of `names`. The pull reader
# and the match position are carried between elements, so a caller can stop
# after any element without the rest of the part being read.
Walker : {
	reader : XmlNs.Reader,
	part : Str,
	family : NamespaceFamily,
	names : List(Str),
	check_worksheet : Bool,
	depth : U64,
	matched : U64,
	saw_container : Bool,
	worksheet_alternate : Bool,
}

walker : Part, Xlsx.Limits, NamespaceFamily, List(Str), [WorksheetGrid, AnyContainers] -> Try(Walker, Failure)
walker = |part, limits, family, names, containers| {
	props : Xml.ReaderProps
	props = { max_depth: limits.max_xml_depth, max_elements: limits.max_xml_elements, max_attributes: limits.max_xml_attributes }
	reader = XmlNs.reader(part.text, props) ? |error| xml_failure(part.path, error)
	Ok(
		{
			reader,
			part: part.path,
			family,
			names,
			check_worksheet: containers == WorksheetGrid,
			depth: 0,
			matched: 0,
			saw_container: Bool.False,
			worksheet_alternate: Bool.False,
		},
	)
}

walk_next : Walker -> Try([Found(ElementData, Walker), Finished], Failure)
walk_next = |state| {
	path = state.part
	names = state.names
	check_worksheet = state.check_worksheet
	# The container is the element immediately above the nodes we deliver.
	parent_depth = names.len() - 2
	parent_name = names.get(parent_depth) ?? ""
	wrap_xml_error = |error| xml_failure(path, error)
	var $reader = state.reader
	var $depth = state.depth
	var $matched = state.matched
	var $saw_container = state.saw_container
	var $worksheet_alternate = state.worksheet_alternate
	while Bool.True {
		match $reader.next() {
			Event(Start(start), rest) => {
				matches = $depth == $matched and in_family(start.name, state.family) and names.get($matched) == Ok(start.name.local)
				if matches and $matched + 1 == names.len() {
					match rest.element() {
						Element(Element(item), next) => {
							resumed = {
								..state,
								reader: next,
								depth: $depth,
								matched: $matched,
								saw_container: $saw_container,
								worksheet_alternate: $worksheet_alternate,
							}
							return Ok(Found(item, resumed))
						}
						Failed(error) => return Err(wrap_xml_error(error))
						_ => {
							{ line, column } = rest.location()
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
						return Err(UnexpectedRoot({ part: path, expected: names.first() ?? "" }))
					} else if check_worksheet and $depth == $matched and is_alternate_content(start.name) {
						if $matched == parent_depth {
							# This may wrap non-grid content such as a drawing.
							# Only require a diagnosis here when the grid is absent.
							$worksheet_alternate = Bool.True
						} else {
							return Err(UnsupportedWorksheetMarkup({ part: path, container: SheetData }))
						}
					}
					$depth = $depth + 1
					$reader = rest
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
						return Err(UnsupportedWorksheetMarkup({ part: path, container: Worksheet }))
					}
					return Err(InvalidContainer({ part: path, name: parent_name, reason: Missing }))
				}
				return Ok(Finished)
			}
			Failed(error) => return Err(wrap_xml_error(error))
		}
	}
}

# Fold over every element a walk delivers, for parts read in one go.
fold_elements : Part, Xlsx.Limits, NamespaceFamily, List(Str), [WorksheetGrid, AnyContainers], a, (a, ElementData -> Try(a, Failure)) -> Try(a, Failure)
fold_elements = |part, limits, family, names, containers, initial, step| {
	var $walker = walker(part, limits, family, names, containers)?
	var $acc = initial
	while Bool.True {
		match walk_next($walker)? {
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

next_row : List(Str), Walker, U32 -> Try((Try(Xlsx.Row, Xlsx.RowsError), RowState), [NoMore])
next_row = |strings, current, previous|
	match walk_next(current) {
		Ok(Found(element, rest)) =>
			match read_row(current.part, strings, previous, element) {
				Ok(row) => Ok((Ok(row), Reading({ walker: rest, previous: row.number })))
				Err(failure) => Ok((Err(rows_error(failure)), Ended))
			}
		Ok(Finished) => Err(NoMore)
		Err(failure) => Ok((Err(rows_error(failure)), Ended))
	}

is_alternate_content : XmlNs.Name -> Bool
is_alternate_content = |name| name.local == "AlternateContent" and name.namespace == Uri("http://schemas.openxmlformats.org/markup-compatibility/2006")

read_row : Str, List(Str), U32, ElementData -> Try(Xlsx.Row, Failure)
read_row = |path, strings, previous, row| {
	number = match attribute(row.attributes, "r") {
		Ok(raw) => {
			parsed = xml_index(raw, U32.from_str) ? |_| InvalidRow({ part: path, number: raw, reason: Number })
			if parsed == 0 or parsed > Coordinate.max_row {
				return Err(InvalidRow({ part: path, number: raw, reason: Number }))
			}
			# Rows are sorted and each is listed once (ECMA-376 Part 1, 18.3.1.73).
			if parsed <= previous {
				return Err(InvalidRow({ part: path, number: raw, reason: Order }))
			}
			parsed
		}
		Err(_) => {
			if previous == Coordinate.max_row {
				return Err(InvalidRow({ part: path, number: (previous.to_u64() + 1).to_str(), reason: Number }))
			}
			previous + 1
		}
	}

	var $cells = List.with_capacity(row.children.len())
	var $column = 0.U32
	for child in row.children {
		match child {
			Element(element) if is_sheet_name(element.name, "c") => {
				cell = read_cell(path, strings, number, $column, element)?
				$cells = $cells.append(cell)
				$column = cell.column
			}
			Element(element) if is_alternate_content(element.name) => return Err(UnsupportedWorksheetMarkup({ part: path, container: Row(number) }))
			_ => {}
		}
	}
	Ok({ number, cells: $cells })
}

read_cell : Str, List(Str), U32, U32, ElementData -> Try(Xlsx.Cell, Failure)
read_cell = |path, strings, row, previous, element| {
	{ reference, column } = match attribute(element.attributes, "r") {
		Ok(address) => {
			coordinate = Coordinate.parse(address) ? |_| InvalidCell({ part: path, reference: address, reason: Reference })
			if coordinate.row != row {
				return Err(InvalidCell({ part: path, reference: address, reason: Reference }))
			}
			# Cells within a row are sorted by column and listed once.
			if coordinate.column <= previous {
				return Err(InvalidCell({ part: path, reference: address, reason: Order }))
			}
			{ reference: address, column: coordinate.column }
		}
		Err(_) => {
			next = previous + 1
			if next > Coordinate.max_column {
				return Err(InvalidCell({ part: path, reference: Coordinate.reference({ row, column: next }), reason: Reference }))
			}
			{ reference: Coordinate.reference({ row, column: next }), column: next }
		}
	}

	style = match attribute(element.attributes, "s") {
		Ok(raw) => xml_index(raw, U32.from_str) ? |_| InvalidCell({ part: path, reference, reason: Style })
		Err(_) => 0
	}
	var $formula = Constant
	var $raw = Err(Missing)
	var $inline = ""
	for child in element.children {
		match child {
			Element(node) if is_sheet_name(node.name, "v") => {
				$raw = Ok(text_content(node))
			}
			Element(node) if is_sheet_name(node.name, "is") => {
				$inline = rich_text(node)
			}
			Element(node) if is_sheet_name(node.name, "f") => {
				$formula = read_formula(node) ? |_| InvalidCell({ part: path, reference, reason: Formula })
			}
			Element(node) if is_alternate_content(node.name) => return Err(UnsupportedWorksheetMarkup({ part: path, container: Cell(reference) }))
			_ => {}
		}
	}
	kind = attribute(element.attributes, "t") ?? "n"
	value = cell_value(strings, kind, $raw, $inline) ? |reason| InvalidCell({ part: path, reference, reason })
	Ok({ column, style: Xlsx.Style.(style), value, formula: $formula })
}

# The formula types of ST_CellFormulaType. The calculation hints ca, aca
# and bx, and the deleted-input flags of data tables, are not modelled.
read_formula : ElementData -> Try(Xlsx.Formula, [Invalid])
read_formula = |node| {
	text = text_content(node)
	attr = |name| attribute(node.attributes, name).map_ok(trim_xml_space).map_err(|_| Invalid)
	match attr("t") ?? "normal" {
		"normal" => Ok(Formula(text))
		"shared" => {
			group = xml_index(attr("si")?, U32.from_str) ? |_| Invalid
			role = match attr("ref") {
				Ok(range) => Source({ text, range })
				Err(_) => Member
			}
			Ok(SharedFormula({ group, role }))
		}
		"array" => Ok(ArrayFormula({ text, range: attr("ref")? }))
		"dataTable" => {
			range = attr("ref")?
			first = attr("r1")?
			input =
				if xml_flag(attr("dt2D"))? {
					RowAndColumn({ row: first, column: attr("r2")? })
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

cell_value : List(Str), Str, Try(Str, [Missing]), Str -> Try(Xlsx.Value, [Reference, Style, Value, Type, SharedStringIndex, Formula])
cell_value = |strings, kind, raw, inline| {
	if kind == "inlineStr" {
		return Ok(Text(inline))
	}
	if kind == "str" {
		return Ok(
			match raw {
				Ok(value) => Text(decode_xstring(value))
				Err(_) => Blank
			},
		)
	}

	# An empty cache carries no typed value. String caches above distinguish
	# a missing element from an explicitly cached empty string.
	value = trim_xml_space(raw ?? "")
	if value.is_empty() and ["n", "b", "e", "d", "s"].contains(kind) {
		return Ok(Blank)
	}
	match kind {
		"b" => {
			match value {
				"0" | "false" => Ok(Boolean(Bool.False))
				"1" | "true" => Ok(Boolean(Bool.True))
				_ => Err(Value)
			}
		}
		"n" => {
			# Roc's float parser also accepts hexadecimal numbers and digit
			# separators. Worksheet numeric values use finite decimal doubles.
			if value.to_utf8().all(|byte| is_digit(byte) or byte == '.' or byte == '+' or byte == '-' or byte == 'e' or byte == 'E') {
				match F64.from_str(value) {
					Ok(number) if number.is_finite() => Ok(Number(Xlsx.Number.(value)))
					_ => Err(Value)
				}
			} else {
				Err(Value)
			}
		}
		"s" => {
			index = xml_index(value, U64.from_str) ? |_| SharedStringIndex
			content = strings.get(index) ? |_| SharedStringIndex
			Ok(Text(content))
		}
		"e" => Ok(Error(cell_error(value)))
		"d" => Ok(IsoDate(value))
		_ => Err(Type)
	}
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

# Spreadsheet indexes are decimal integers. Trim XML whitespace before
# parsing, and reject Roc-specific digit separators and radix prefixes.
xml_index : Str, (Str -> Try(a, b)) -> Try(a, [InvalidIndex])
xml_index = |raw, convert| {
	value = trim_xml_space(raw)
	digits = if (value.starts_with("+")) value.to_utf8().drop_first(1) else value.to_utf8()
	if digits.is_empty() or !digits.all(is_digit) {
		Err(InvalidIndex)
	} else {
		convert(value).map_err(|_| InvalidIndex)
	}
}

# XML Schema collapses only space, tab, LF and CR around typed values.
trim_xml_space : Str -> Str
trim_xml_space = |text| {
	bytes = text.to_utf8()
	var $start = 0.U64
	var $end = bytes.len()
	while $start < $end and is_xml_space(bytes.get($start) ?? 0) {
		$start = $start + 1
	}
	while $start < $end and is_xml_space(bytes.get($end - 1) ?? 0) {
		$end = $end - 1
	}
	if $start == 0 and $end == bytes.len() {
		text
	} else {
		Str.from_utf8_lossy(bytes.sublist({ start: $start, len: $end - $start }))
	}
}

is_xml_space : U8 -> Bool
is_xml_space = |byte| byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r'

text_content : ElementData -> Str
text_content = |node| {
	match node.children {
		[Text(text)] => text
		_ => {
			var $bytes = []
			for child in node.children {
				match child {
					Text(text) => {
						$bytes = $bytes.concat(text.to_utf8())
					}
					Element(_) => {}
				}
			}
			Str.from_utf8_lossy($bytes)
		}
	}
}

rich_text : ElementData -> Str
rich_text = |element| {
	match element.children {
		[Element(t)] if is_sheet_name(t.name, "t") => return decode_xstring(text_content(t))
		_ => {}
	}
	var $bytes = []
	for child in element.children {
		match child {
			Element(t) if is_sheet_name(t.name, "t") => {
				$bytes = $bytes.concat(decode_xstring(text_content(t)).to_utf8())
			}
			Element(run) if is_sheet_name(run.name, "r") => {
				for run_child in run.children {
					match run_child {
						Element(t) if is_sheet_name(t.name, "t") => {
							$bytes = $bytes.concat(decode_xstring(text_content(t)).to_utf8())
						}
						_ => {}
					}
				}
			}
			_ => {}
		}
	}
	Str.from_utf8_lossy($bytes)
}

# Shared strings need only their direct text and rich-text runs. Consume source
# events to avoid building a temporary XML tree for each table entry.
# The current depth also tracks ignored subtrees, so only the direct
# si/t and si/r/t paths contribute text.
SharedStringState : {
	depth : U64,
	scope : [OutsideItem, InItem, InRun],
	text_depth : U64,
	text : Str,
	value : Str,
	wrong_root : Bool,
	strings : List(Str),
}

read_shared_strings : Part, Xlsx.Limits -> Try(List(Str), Failure)
read_shared_strings = |part, limits| {
	props : Xml.ReaderProps
	props = { max_depth: limits.max_xml_depth, max_elements: limits.max_xml_elements, max_attributes: limits.max_xml_attributes }
	initial : SharedStringState
	initial = { depth: 0, scope: OutsideItem, text_depth: 0, text: "", value: "", wrong_root: Bool.False, strings: [] }
	read = XmlNs.fold_source(part.text, props, initial, read_shared_event) ? |error| xml_failure(part.path, error)
	if read.wrong_root {
		Err(UnexpectedRoot({ part: part.path, expected: "sst" }))
	} else {
		Ok(read.strings)
	}
}

read_shared_event : SharedStringState, XmlNs.SourceEvent -> SharedStringState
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
					{ ..child, text_depth: child.depth }
				} else {
					child
				}
			}
		}
		End(_) => {
			parent = { ..state, depth: state.depth - 1 }
			if state.text_depth == state.depth {
				decoded = decode_xstring(state.text)
				{ ..parent, text_depth: 0, text: "", value: append_text(state.value, decoded) }
			} else if state.scope == InRun and state.depth == 3 {
				{ ..parent, scope: InItem }
			} else if state.scope == InItem and state.depth == 2 {
				{ ..parent, scope: OutsideItem, value: "", strings: state.strings.append(state.value) }
			} else {
				parent
			}
		}
		Text(fragment) | CData(fragment) if state.text_depth == state.depth =>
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

# ST_Xstring decoding takes one pass, so an escaped underscore does not
# introduce another escape. A UTF-16 surrogate pair is decoded as one scalar.
decode_xstring : Str -> Str
decode_xstring = |text| {
	if !text.contains("_x") {
		return text
	}
	input = text.to_utf8()
	var $output = List.with_capacity(input.len())
	var $index = 0.U64
	while $index < input.len() {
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
			_ => {
				$output = $output.append(input.get($index) ?? 0)
				$index = $index + 1
			}
		}
	}
	Str.from_utf8_lossy($output)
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
	rows = test_sheet("<s:row r='3'><s:c r='B3' t='b'><s:v>1</s:v></s:c><s:c><s:f t='array' ref='C3'>SUM(1,2)</s:f><s:v>3.0</s:v></s:c></s:row><s:row><s:c t='inlineStr' s='2'><s:is><s:r><s:t> a_x000D_</s:t></s:r><s:rPh sb='0' eb='1'><s:t>ignored</s:t></s:rPh><s:r><s:t>_xD83D__xDE00__x005F_x0042_</s:t></s:r></s:is></s:c></s:row>")?
	rows == [
		{
			number: 3,
			cells: [
				{ column: 2, style: Xlsx.Style.(0), value: Boolean(Bool.True), formula: Constant },
				{ column: 3, style: Xlsx.Style.(0), value: Number(Xlsx.Number.("3.0")), formula: ArrayFormula({ text: "SUM(1,2)", range: "C3" }) },
			],
		},
		{ number: 4, cells: [{ column: 1, style: Xlsx.Style.(2), value: Text(" a\r😀_x0042_"), formula: Constant }] },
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

## Error values are tags, with unfamiliar codes kept as spelled.
expect {
	codes = ["#NULL!", "#DIV/0!", "#VALUE!", "#REF!", "#NAME?", "#NUM!", "#N/A", "#SPILL!"]
	cells = Str.join_with(codes.map(|code| "<s:c t='e'><s:v>${code}</s:v></s:c>"), "")
	rows = test_sheet("<s:row>${cells}<s:c t='d'><s:v>2025-02-03</s:v></s:c></s:row>")?
	rows.first()?.cells.map(|cell| cell.value) == [Error(Null), Error(DivZero), Error(BadValue), Error(BadRef), Error(BadName), Error(BadNum), Error(NotAvailable), Error(Other("#SPILL!")), IsoDate("2025-02-03")]
}

## Each formula type of the file format has its own tag.
expect {
	rows = test_sheet("<s:row><s:c><s:f t='shared' ref=' A1:A2 ' si='0'>B1</s:f></s:c><s:c><s:f t='shared' si=' 0 '/></s:c><s:c><s:f ca='1' t='normal'>NOW()</s:f></s:c><s:c><s:f t='dataTable' ref='D1:E2' r1='A9'/></s:c><s:c><s:f t='dataTable' ref='D1:E2' dtr='1' r1='A9'/></s:c><s:c><s:f t='dataTable' ref='D1:E2' dt2D='true' r1='A9' r2='B9'/></s:c></s:row>")?
	rows.first()?.cells.map(|cell| cell.formula) == [
		SharedFormula({ group: 0, role: Source({ text: "B1", range: "A1:A2" }) }),
		SharedFormula({ group: 0, role: Member }),
		Formula("NOW()"),
		DataTableFormula({ range: "D1:E2", input: Column("A9") }),
		DataTableFormula({ range: "D1:E2", input: Row("A9") }),
		DataTableFormula({ range: "D1:E2", input: RowAndColumn({ row: "A9", column: "B9" }) }),
	]
}

## A formula missing what its type requires is a located error.
expect {
	invalid = Err(InvalidCell({ part: "separate/data.xml", reference: "A1", reason: Formula }))
	["<s:f t='shared'/>", "<s:f t='array'>1</s:f>", "<s:f t='dataTable' ref='A1'/>", "<s:f t='dataTable' ref='A1' r1='B1' dt2D='1'/>", "<s:f t='dataTable' ref='A1' r1='B1' dtr='yes'/>", "<s:f t='other'/>"]
		.all(|body| test_sheet("<s:row><s:c>${body}</s:c></s:row>") == invalid)
}

## Cell references name a row and a column.
expect Xlsx.cell_reference({ row: 7, column: 2 }) == "B7" and Xlsx.cell_reference({ row: 1_048_576, column: 16_384 }) == "XFD1048576"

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

## Package and XML limits are reported against the limit and where they were exceeded.
expect {
	bytes = Xlsx.create({ headers: ["A"], rows: [] })
	Xlsx.open(bytes, { max_entries: 4 }).map_ok(|_| {}) == Err(LimitExceeded({ limit: MaxEntries, max: 4, at: Package }))
		and Xlsx.open(bytes, { max_xml_depth: 1 }).map_ok(|_| {}) == Err(LimitExceeded({ limit: MaxXmlDepth, max: 1, at: Part("_rels/.rels") }))
		and Xlsx.open([], {}).map_ok(|_| {}) == Err(InvalidArchive(NotZip))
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
expect {
	match test_sheet("<s:row/><s:row><s:c></s:row>") {
		Err(InvalidXml({ part: "separate/data.xml", .. })) => Bool.True
		_ => Bool.False
	}
}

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
	$first.map_ok(|row| row.number) == Ok(2) and items.len() == 2 and items.get(1).map_ok(Try.is_err) == Ok(Bool.True)
}

## XML can be encoded in UTF-16 in either byte order, including supplementary scalars.
expect {
	xml_text([0xFF, 0xFE, 0xA9, 0x03, 0x3D, 0xD8, 0x80, 0xDE]) == Ok("Ω🚀")
		and xml_text([0xFE, 0xFF, 0x03, 0xA9, 0xD8, 0x3D, 0xDE, 0x80]) == Ok("Ω🚀")
		and xml_text([0xFF, 0xFE, 0x3D, 0xD8]) == Err(InvalidEncoding)
		and xml_text([0xFE, 0xFF, 0xDE, 0x80]) == Err(InvalidEncoding)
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

## The shared-string scanner preserves item indices, XML text fragments and rich runs.
expect {
	part = { path: "shared.xml", text: "<m:sst xmlns:m='${sheet_ns}' xmlns:other='urn:other'><m:si/><other:si><m:t>not an item</m:t></other:si><m:si><m:t>a<![CDATA[_x00]]>0D_&amp;b</m:t></m:si><m:si><m:r><m:rPr/><m:t>A</m:t></m:r><m:rPh sb='0' eb='1'><m:t>phonetic</m:t></m:rPh><m:r><m:t>C</m:t></m:r></m:si></m:sst>" }
	read_shared_strings(part, {}) == Ok(["", "a\r&b", "AC"])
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
alternate_with_fallback : Str -> Str
alternate_with_fallback = |body| "<compat:AlternateContent xmlns:compat='http://schemas.openxmlformats.org/markup-compatibility/2006'><compat:Choice Requires='s'>${body}</compat:Choice><compat:Fallback>${body}</compat:Fallback></compat:AlternateContent>"

## AlternateContent at worksheet data positions cannot silently drop whole rows or caches.
expect {
	path = "separate/data.xml"
	grid_wrapper = alternate_with_fallback("<s:sheetData><s:row/></s:sheetData>")
	row_wrapper = alternate_with_fallback("<s:row r='2'><s:c><s:v>1</s:v></s:c></s:row>")
	cell_wrapper = alternate_with_fallback("<s:c r='B2'><s:v>1</s:v></s:c>")
	cache_wrapper = alternate_with_fallback("<s:v>1</s:v>")
	test_worksheet(grid_wrapper, {}) == Err(UnsupportedWorksheetMarkup({ part: path, container: Worksheet }))
		and test_sheet("<s:row/>${row_wrapper}") == Err(UnsupportedWorksheetMarkup({ part: path, container: SheetData }))
		and test_sheet("<s:row r='2'><s:c r='A2'/>${cell_wrapper}</s:row>") == Err(UnsupportedWorksheetMarkup({ part: path, container: Row(2) }))
		and test_sheet("<s:row><s:c r='C1'><s:f>1</s:f>${cache_wrapper}</s:c></s:row>") == Err(UnsupportedWorksheetMarkup({ part: path, container: Cell("C1") }))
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

## Content type constants
content_type_relationships : Str
content_type_relationships = "application/vnd.openxmlformats-package.relationships+xml"

content_type_xml : Str
content_type_xml = "application/xml"

content_type_sheet_main : Str
content_type_sheet_main = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"

content_type_worksheet : Str
content_type_worksheet = "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"

## Create a cell with inline string value
create_inline_str_cell : Str, Str -> Node
create_inline_str_cell = |cell_ref, value|
	Node.element(
		"c",
		Dict.from_list([("r", cell_ref), ("t", "inlineStr")]),
		[
			Node.element(
				"is",
				Dict.empty(),
				[
					# Without xml:space, Excel trims leading and trailing whitespace
					Node.element("t", Dict.single("xml:space", "preserve"), [cell_text(value)]),
				],
			),
		],
	)

## The text of a cell, encoded the way Excel does so that any string
## round-trips.
##
## XML cannot express the control characters other than tab and newline,
## nor U+FFFE and U+FFFF. Excel writes those as `_xHHHH_` and decodes the
## sequence on load. Since it decodes every `_xHHHH_` it sees, a literal one
## in the input has its `_x` written as `_x005F_x` to keep it literal. So has
## a `_xHHHH` without the closing underscore, because the text after it may
## be encoded and would then supply that underscore.
##
## A carriage return is written as `_x000D_` too, although XML can express
## it as `&#13;`. OOXML says it shall be escaped (ST_Xstring, as Microsoft
## implements it), and Excel for Mac reads `&#13;` followed by a newline as
## a line break and a space.
##
## The carriage return and the literal `_xHHHH` are Excel's rules rather
## than XML's, so they are handled here first. What XML itself cannot express
## is then replaced by roc-xml, in the same `_xHHHH_` spelling. None of this
## can fail.
cell_text : Str -> Node
cell_text = |value|
	Node.text_lossy(escape_for_excel(value), ReplaceWith(excel_escape))

# Carriage returns encoded and a literal `_xHHHH` kept literal. Most cells
# hold neither and skip the byte walk.
escape_for_excel : Str -> Str
escape_for_excel = |value|
	if value.contains("\r") or value.contains("_x") {
		escape_for_excel_bytes(value.to_utf8())
	} else {
		value
	}

escape_for_excel_bytes : List(U8) -> Str
escape_for_excel_bytes = |bytes| {
	out = bytes.fold_with_index(
		List.with_capacity(bytes.len()),
		|acc, byte, index|
			if byte == 0xD {
				acc.concat(excel_escape(0xD).to_utf8())
			} else if byte == '_' and starts_excel_escape(bytes, index) {
				# Keep a literal _xHHHH literal: Excel decodes _x005F_ to _
				acc.concat("_x005F_".to_utf8())
			} else {
				acc.append(byte)
			},
	)
	# Only ASCII bytes were replaced, so no character was split
	Str.from_utf8_lossy(out)
}

## Whether `_xHHHH` starts at `index`. The closing underscore is not asked
## for: `_x005F` followed by a bell would otherwise be written as
## `_x005F_x0007_`, which Excel reads as `_` and a literal `x0007_`.
starts_excel_escape : List(U8), U64 -> Bool
starts_excel_escape = |bytes, index|
	match bytes.sublist({ start: index, len: 6 }) {
		['_', 'x', a, b, c, d] => [a, b, c, d].all(is_hex_digit)
		_ => Bool.False
	}

is_hex_digit : U8 -> Bool
is_hex_digit = |b| hex_value(b).is_ok()

## `_xHHHH_` for a code point. Four digits cover everything this is called
## with: control characters and the two non-characters.
excel_escape : U32 -> Str
excel_escape = |code_point|
	Str.from_utf8_lossy([
		'_',
		'x',
		hex_digit(code_point // 0x1000),
		hex_digit((code_point // 0x100) % 16),
		hex_digit((code_point // 0x10) % 16),
		hex_digit(code_point % 16),
		'_',
	])

hex_digit : U32 -> U8
hex_digit = |n|
	if n < 10 {
		'0' + n.to_u8_wrap()
	} else {
		'A' + (n - 10).to_u8_wrap()
	}

## [Content_Types].xml, rendered and proven well-formed at compile time
content_types_xml : Str
content_types_xml = {
	Ok(root) = Element.new(
		"Types",
		Dict.single("xmlns", xmlns_package),
		[
			Node.element("Default", Dict.from_list([("Extension", "rels"), ("ContentType", content_type_relationships)]), []),
			Node.element("Default", Dict.from_list([("Extension", "xml"), ("ContentType", content_type_xml)]), []),
			Node.element("Override", Dict.from_list([("PartName", "/xl/workbook.xml"), ("ContentType", content_type_sheet_main)]), []),
			Node.element("Override", Dict.from_list([("PartName", "/xl/worksheets/sheet1.xml"), ("ContentType", content_type_worksheet)]), []),
		],
	)

	Document.render(root)
}

## _rels/.rels, rendered and proven well-formed at compile time
rels_xml : Str
rels_xml = {
	Ok(root) = Element.new(
		"Relationships",
		Dict.single("xmlns", xmlns_relationships),
		[
			Node.element(
				"Relationship",
				Dict.from_list([
					("Id", "rId1"),
					("Type", "${xmlns_office_document}/officeDocument"),
					("Target", "xl/workbook.xml"),
				]),
				[],
			),
		],
	)

	Document.render(root)
}

## xl/workbook.xml, rendered and proven well-formed at compile time
workbook_xml : Str
workbook_xml = {
	Ok(root) = Element.new(
		"workbook",
		Dict.from_list([("xmlns", xmlns_spreadsheetml), ("xmlns:r", xmlns_office_document)]),
		[
			Node.element(
				"sheets",
				Dict.empty(),
				[
					Node.element("sheet", Dict.from_list([("name", "Sheet1"), ("sheetId", "1"), ("r:id", "rId1")]), []),
				],
			),
		],
	)

	Document.render(root)
}

## xl/_rels/workbook.xml.rels, rendered and proven well-formed at compile time
workbook_rels_xml : Str
workbook_rels_xml = {
	Ok(root) = Element.new(
		"Relationships",
		Dict.single("xmlns", xmlns_relationships),
		[
			Node.element(
				"Relationship",
				Dict.from_list([
					("Id", "rId1"),
					("Type", "${xmlns_office_document}/worksheet"),
					("Target", "worksheets/sheet1.xml"),
				]),
				[],
			),
		],
	)

	Document.render(root)
}

## Render the worksheet a row at a time. The ZIP compressor takes the
## complete worksheet bytes, but the XML tree only needs to hold one row.
generate_sheet : List(Str), List(List(Str)) -> Str
generate_sheet = |headers, rows| {
	prefix = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<worksheet xmlns=\"${xmlns_spreadsheetml}\"><sheetData>"
	var $xml = List.concat(prefix.to_utf8(), render_row("1", headers))
	var $number = 2.U64
	for row in rows {
		$xml = List.concat($xml, render_row($number.to_str(), row))
		$number = $number + 1
	}
	Str.from_utf8_lossy(List.concat($xml, "</sheetData></worksheet>".to_utf8()))
}

render_row : Str, List(Str) -> List(U8)
render_row = |number, row|
	Element.new_lossy("row", Dict.single("r", number), row_cells(number, row), Drop).render().to_utf8()

row_cells : Str, List(Str) -> List(Node)
row_cells = |number, row|
	row.map_with_index(|value, index| create_inline_str_cell("${Coordinate.column_letters((index + 1).to_u32_wrap())}${number}", value))

# Create produces non-empty output
expect Xlsx.create({ headers: ["A"], rows: [] }).len() > 0

# Create with headers and rows produces non-empty output
expect {
	bytes = Xlsx.create({
		headers: ["Name", "Age"],
		rows: [["Alice", "30"], ["Bob", "25"]],
	})
	bytes.len() > 0
}

# The same input gives the same bytes, so the output can be cached or compared
expect {
	input = { headers: ["Name", "Age"], rows: [["Alice", "30"], ["Bob\u(7)", "_x0041_"], []] }
	Xlsx.create(input) == Xlsx.create(input)
}

# Rows without headers
expect {
	sheet = generate_sheet([], [["a", "b"]])
	sheet.contains("<row r=\"1\"></row>") and sheet.contains("r=\"B2\"")
}

# An empty row keeps its number, so the rows after it stay where they were
expect {
	sheet = generate_sheet(["A"], [[], ["below"]])
	sheet.contains("<row r=\"2\"></row>") and sheet.contains("<row r=\"3\"><c r=\"A3\"")
}

# Generate_sheet includes header cells with correct references
expect {
	sheet = generate_sheet(["Name", "Age"], [])
	# Should contain cell references A1 and B1 for headers
	sheet.contains("r=\"A1\"") and sheet.contains("r=\"B1\"")
}

# Generate_sheet includes header values
expect {
	sheet = generate_sheet(["Name", "Age"], [])
	sheet.contains(">Name</t>") and sheet.contains(">Age</t>")
}

# Generate_sheet includes data rows with correct row numbers
expect {
	sheet = generate_sheet(["Name"], [["Alice"], ["Bob"]])
	# Row 1 is header, rows 2 and 3 are data
	sheet.contains("r=\"A2\"") and sheet.contains("r=\"A3\"")
}

# Generate_sheet includes data values
expect {
	sheet = generate_sheet(["Name"], [["Alice"], ["Bob"]])
	sheet.contains(">Alice</t>") and sheet.contains(">Bob</t>")
}

# Generate_sheet with multiple columns
expect {
	sheet = generate_sheet(["A", "B", "C"], [["1", "2", "3"]])
	sheet.contains("r=\"A2\"")
		and sheet.contains("r=\"B2\"")
			and sheet.contains("r=\"C2\"")
}

# Generate_sheet has XML declaration
expect {
	sheet = generate_sheet(["Test"], [])
	sheet.starts_with("<?xml version=\"1.0\" encoding=\"UTF-8\"?>")
}

# Generate_sheet has worksheet element with correct namespace
expect {
	sheet = generate_sheet(["Test"], [])
	sheet.contains("<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">")
}

# Content types cover both defaults and both overrides
expect
	content_types_xml.contains("<Types xmlns=")
		and content_types_xml.contains("Extension=\"rels\"")
			and content_types_xml.contains("Extension=\"xml\"")

# The package relationships point at the workbook
expect rels_xml.contains("Target=\"xl/workbook.xml\"")

# The workbook lists the one sheet
expect workbook_xml.contains("name=\"Sheet1\"") and workbook_xml.contains("sheetId=\"1\"")

# The workbook relationships point at the worksheet
expect workbook_rels_xml.contains("Target=\"worksheets/sheet1.xml\"")

# Empty headers and rows still produces valid structure
expect {
	sheet = generate_sheet([], [])
	sheet.contains("<sheetData>") and sheet.contains("</sheetData>")
}

# Special characters in cell values are escaped
expect {
	sheet = generate_sheet(["Test"], [["<script>alert('xss')</script>"]])
	# The XML should escape < and >
	sheet.contains("&lt;script&gt;") and sheet.contains("&lt;/script&gt;")
}

# Ampersand in cell values is escaped
expect {
	sheet = generate_sheet(["Company"], [["Ben & Jerry's"]])
	sheet.contains("Ben &amp; Jerry")
}

# Cells are marked as inline strings
expect {
	sheet = generate_sheet(["Test"], [["Value"]])
	sheet.contains("t=\"inlineStr\"")
}

# Unicode characters (emoji, non-ASCII)
expect {
	sheet = generate_sheet(["Name"], [["Héllo 世界 🎉"]])
	sheet.contains("Héllo 世界 🎉")
}

# Empty string cell values
expect {
	sheet = generate_sheet(["A", "B", "C"], [["", "middle", ""]])
	sheet.contains("<t xml:space=\"preserve\"></t>") and sheet.contains(">middle</t>")
}

# Every text element asks Excel to keep whitespace as it is
expect {
	sheet = generate_sheet(["Notes"], [["Line1\nLine2\nLine3"], ["  padded  "]])
	sheet.contains("<t xml:space=\"preserve\">Line1\nLine2\nLine3</t>")
		and sheet.contains("<t xml:space=\"preserve\">  padded  </t>")
}

# Row with fewer cells than headers (sparse row)
expect {
	sheet = generate_sheet(["A", "B", "C"], [["only one"]])
	# Should still produce valid XML with just one cell
	sheet.contains(">only one</t>")
}

# Row with more cells than headers (extra cells)
expect {
	sheet = generate_sheet(["A"], [["one", "two", "three"]])
	# All cells should be included
	sheet.contains(">one</t>")
		and sheet.contains(">two</t>")
			and sheet.contains(">three</t>")
}

# Cell values without anything to encode come back as they are
expect cell_text("") == Node.text("")
expect cell_text("plain text, tabs\tand\nnewlines\n") == Node.text("plain text, tabs\tand\nnewlines\n")
expect cell_text("snake_xylophone") == Node.text("snake_xylophone")
expect cell_text("Héllo 世界 🎉") == Node.text("Héllo 世界 🎉")

# Control characters become Excel's _xHHHH_ sequences
expect cell_text("bell\u(7)") == Node.text("bell_x0007_")
expect cell_text("\u(0)") == Node.text("_x0000_")
expect cell_text("a\u(1B)[0m") == Node.text("a_x001B_[0m")
expect cell_text("\u(1)\u(2)") == Node.text("_x0001__x0002_")

# A carriage return is encoded too, as OOXML asks and Excel does
expect cell_text("a\r\nb") == Node.text("a_x000D_\nb")

# So do the two non-characters, which are three bytes each
expect cell_text("a\u(FFFE)b") == Node.text("a_xFFFE_b")
expect cell_text("\u(FFFF)") == Node.text("_xFFFF_")

# A literal _xHHHH in the input is kept literal for Excel, closed or not
expect cell_text("_x0041_") == Node.text("_x005F_x0041_")
expect cell_text("see _xBEEF_ here") == Node.text("see _x005F_xBEEF_ here")
expect cell_text("_xbeef_") == Node.text("_x005F_xbeef_")
expect cell_text("_x0041") == Node.text("_x005F_x0041")
expect cell_text("_x0041z") == Node.text("_x005F_x0041z")

# Every literal one is kept literal, wherever it stands
expect cell_text("__x0041_") == Node.text("__x005F_x0041_")
expect cell_text("_x0041__x0042_") == Node.text("_x005F_x0041__x005F_x0042_")
expect cell_text("a_x0041_b_x0042") == Node.text("a_x005F_x0041_b_x005F_x0042")

# Text that is already escaped is a literal like any other, and reads back as it was given
expect cell_text("_x005F_x0041_") == Node.text("_x005F_x005F_x005F_x0041_")

# The bytes of a character next to one are left whole
expect cell_text("é_x0041_é") == Node.text("é_x005F_x0041_é")
expect cell_text("🎉_x0041\u(7)世") == Node.text("🎉_x005F_x0041_x0007_世")

# An unclosed one cannot be closed by the encoding of what follows it
expect cell_text("_x005F\u(7)") == Node.text("_x005F_x005F_x0007_")
expect cell_text("_x0041\r") == Node.text("_x005F_x0041_x000D_")
expect cell_text("_x0041\u(FFFE)") == Node.text("_x005F_x0041_xFFFE_")

# Without four hex digits after `_x` there is nothing for Excel to decode
expect cell_text("_x41_") == Node.text("_x41_")
expect cell_text("_x004") == Node.text("_x004")
expect cell_text("_xZZZZ_") == Node.text("_xZZZZ_")
expect cell_text("_X0041_") == Node.text("_X0041_")
expect cell_text("ends in _x") == Node.text("ends in _x")
expect cell_text("_x") == Node.text("_x")
expect cell_text("_x00_x00") == Node.text("_x00_x00")

# Encoded values reach the sheet, so the worksheet is well-formed XML
expect {
	sheet = generate_sheet(["Log"], [["line\u(7)"]])
	sheet.contains(">line_x0007_</t>")
}

# Rendering one row at a time must agree byte for byte with rendering a
# single strictly checked XML tree, including cells with escaped characters.
expect {
	headers = ["Log", "_x0041_"]
	rows = [["bell\u(7)", "\u(0)\u(1B)\u(FFFE)\u(FFFF)"], ["a\r\nb", "<&>\"'", "extra"], []]
	row_nodes = rows.prepend(headers).map_with_index(
		|row, index| {
			number = (index + 1).to_str()
			Node.element("row", Dict.single("r", number), row_cells(number, row))
		},
	)
	match Element.new("worksheet", Dict.single("xmlns", xmlns_spreadsheetml), [Node.element("sheetData", Dict.empty(), row_nodes)]) {
		Ok(checked) => Document.render(checked) == generate_sheet(headers, rows)
		Err(_) => Bool.False
	}
}

# A created workbook reads back, and saving it keeps every cell
expect {
	created = Xlsx.open(Xlsx.create({ headers: ["Name", "Count"], rows: [["élan", "10"]] }), {})?
	saved = Xlsx.open(created.to_bytes(), {})?
	rows = created.sheet("Sheet1")?.read_rows()?
	rows == saved.sheet("sheet1")?.read_rows()? and rows.len() == 2 and saved.sheet("Sheet2").is_err()
}
