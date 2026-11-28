## Read workbook metadata and sparse worksheet rows from an XLSX archive.
import parser.Xml
import parser.XmlNs
import zip.Zip
import Archive

Reader :: [].{

	## A worksheet in workbook order. The path is its ZIP entry name.
	Sheet : { name : Str, path : Str, visibility : [Visible, Hidden, VeryHidden] }

	## A row explicitly present in the worksheet. Its number is one-based.
	Row : { number : U32, cells : List(Cell) }

	## A cell explicitly present in a row. Its column is one-based.
	Cell : {
		reference : Str,
		column : U32,
		style : [NoStyle, Style(U32)],
		value : Value,
		formula : [NoFormula, Formula(FormulaData)],
	}

	## A number keeps its original decimal spelling. A date stored as an
	## Excel serial remains a number with its style. Date denotes an explicit
	## ISO date cell. Formula results are the stored caches, when present.
	Value : [Blank, Text(Str), Number(Str), Boolean(Bool), Error(Str), Date(Str)]

	## A stored formula, including the attributes of shared and array formulas.
	## A dependent shared formula can have empty text and an attribute
	## identifying its group.
	FormulaData : { text : Str, attributes : List({ name : Str, value : Str }) }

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

	## Archive, relationship, XML or worksheet data that prevents a read.
	ReadError : [
		Archive(Zip.ExtractError),
		EmptyEntryName,
		EntryNameTooLong(Str),
		TooManyEntries(U64),
		DuplicatePart(Str),
		MissingPart(Str),
		InvalidPartTarget({ source : Str, target : Str }),
		InvalidXmlEncoding(Str),
		XmlRead({ path : Str, error : XmlNs.ReadError }),
		UnexpectedRoot({ path : Str, expected : Str }),
		InvalidContainer({ path : Str, name : Str, reason : [Missing, Duplicate] }),
		UnsupportedWorksheetMarkup({ path : Str, container : [Worksheet, SheetData, Row(U32), Cell(Str)] }),
		MissingWorkbook,
		MissingRelationship({ path : Str, id : Str }),
		InvalidRelationship({ path : Str, id : Str }),
		DuplicateRelationship({ path : Str, id : Str }),
		DuplicateRelationshipType({ path : Str, kind : Str }),
		InvalidSheet({ path : Str, name : Str }),
		UnknownSheet(Str),
		InvalidRow({ path : Str, number : Str }),
		InvalidCell({ path : Str, reference : Str, reason : [Reference, Style, Value, Type, SharedStringIndex] }),
	]

	## An indexed archive. Worksheet parts are extracted only when requested.
	Workbook :: {
		archive : Archive,
		entries : Dict(Str, Zip.Entry),
		worksheets : List(Sheet),
		strings : List(Str),
		limits : Limits,
		date_system : [Date1900, Date1904],
	}.{

		## The supported worksheets, in workbook order.
		sheets : Workbook -> List(Sheet)
		sheets = |workbook| workbook.worksheets

		## The workbook's epoch for serial dates.
		date_system : Workbook -> [Date1900, Date1904]
		date_system = |workbook| workbook.date_system

		## Fold over explicit worksheet rows in file order. The ZIP reader
		## inflates the selected entry once. The XML reader then handles one
		## row at a time without retaining previous rows or building a sheet DOM.
		## A data-bearing position containing AlternateContent can return
		## UnsupportedWorksheetMarkup because this reader does not select branches.
		## Strings may share the sheet's inflated buffer. Call
		## `Str.release_excess_capacity` on an individual string to keep it
		## without retaining that buffer after the fold.
		fold_rows : Workbook, Sheet, a, (a, Row -> a) -> Try(a, ReadError)
		fold_rows = |workbook, sheet, initial, step| {
			if !workbook.worksheets.any(|known| known.path == sheet.path) {
				return Err(UnknownSheet(sheet.path))
			}
			part = read_part(workbook.archive, workbook.entries, sheet.path, workbook.limits.max_worksheet_bytes)?
			finished = fold_elements(
				part,
				workbook.limits,
				Spreadsheet,
				["worksheet", "sheetData", "row"],
				WorksheetGrid,
				{ acc: initial, previous: 0.U32 },
				|state, element| {
					row = read_row(part.path, workbook.strings, state.previous, element)?
					Ok({ acc: step(state.acc, row), previous: row.number })
				},
			)?
			Ok(finished.acc)
		}

		## Collect the worksheet's sparse rows in file order.
		read_rows : Workbook, Sheet -> Try(List(Row), ReadError)
		read_rows = |workbook, sheet| workbook.fold_rows(sheet, [], |rows, row| List.append(rows, row))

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

	## Open workbook metadata with default limits.
	open : List(U8) -> Try(Workbook, ReadError)
	open = |bytes| Reader.open_with(bytes, {})

	## Open workbook metadata and shared strings within the supplied limits.
	open_with : List(U8), Limits -> Try(Workbook, ReadError)
	open_with = |bytes, limits| {
		source = Archive.open(bytes) ? archive_error
		index = Archive.entries(source)
		if index.len() > limits.max_entries {
			return Err(TooManyEntries(limits.max_entries))
		}
		var $entries = Dict.with_capacity(index.len())
		for entry in index {
			key = ascii_lowercase(entry.path)
			if $entries.contains(key) {
				return Err(DuplicatePart(entry.path))
			}
			$entries = $entries.insert(key, entry)
		}
		root = read_part(source, $entries, "_rels/.rels", limits.max_metadata_bytes)?
		root_relationships = read_relationships(root, limits)?
		workbook_rel = relation_by_type(root.path, root_relationships, "officeDocument")?
		workbook_source = match workbook_rel {
			Ok(rel) => resolve_target("", rel)?
			Err(_) => return Err(MissingWorkbook)
		}
		workbook_part = read_part(source, $entries, workbook_source, limits.max_metadata_bytes)?
		workbook_rels = read_part(source, $entries, relationship_part(workbook_part.path), limits.max_metadata_bytes)?
		relationships = read_relationships(workbook_rels, limits)?
		worksheets = fold_elements(
			workbook_part,
			limits,
			Spreadsheet,
			["workbook", "sheets", "sheet"],
			AnyContainers,
			[],
			|sheets, element| {
				match read_sheet(workbook_part.path, relationships, $entries, element)? {
					Ok(sheet) => Ok(sheets.append(sheet))
					Err(_) => Ok(sheets)
				}
			},
		)?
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
				part = read_part(source, $entries, path, limits.max_shared_strings_bytes)?
				read_shared_strings(part, limits)?
			}
			Err(_) => []
		}
		Ok({ archive: source, entries: $entries, worksheets, strings, limits, date_system })
	}
}

Part : { path : Str, text : Str }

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

ascii_lowercase : Str -> Str
ascii_lowercase = |text| {
	bytes = text.to_utf8()
	if bytes.any(|b| b >= 'A' and b <= 'Z') {
		Str.from_utf8_lossy(bytes.map(|b| if (b >= 'A' and b <= 'Z') b + 32 else b))
	} else {
		text
	}
}

read_part : Archive, Dict(Str, Zip.Entry), Str, U64 -> Try(Part, Reader.ReadError)
read_part = |source, entries, requested, max_bytes| {
	entry = entries.get(ascii_lowercase(requested)) ? |_| MissingPart(requested)
	content = Archive.extract(source, entry, max_bytes) ? Archive
	text = xml_text(content) ? |_| InvalidXmlEncoding(entry.path)
	Ok({ path: entry.path, text })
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

archive_error : Archive.OpenError -> Reader.ReadError
archive_error = |error|
	match error {
		ZipRead(problem) => Archive(problem)
		MissingContentTypes => MissingPart("[Content_Types].xml")
		EmptyEntryName => EmptyEntryName
		EntryNameTooLong(name) => EntryNameTooLong(name)
	}

attribute : List(XmlNs.Attribute), Str -> Try(Str, [Missing])
attribute = |attributes, local| {
	found = attributes.find_first(|item| item.name.namespace == NoNamespace and item.name.local == local) ? |_| Missing
	Ok(found.value)
}

read_relationships : Part, Reader.Limits -> Try(Dict(Str, Relationship), Reader.ReadError)
read_relationships = |part, limits|
	fold_elements(
		part,
		limits,
		Relationships,
		["Relationships", "Relationship"],
		AnyContainers,
		Dict.with_capacity(8),
		|relationships, element| {
			id = attribute(element.attributes, "Id") ? |_| InvalidRelationship({ path: part.path, id: "" })
			kind = attribute(element.attributes, "Type") ? |_| InvalidRelationship({ path: part.path, id })
			target = attribute(element.attributes, "Target") ? |_| InvalidRelationship({ path: part.path, id })
			mode = attribute(element.attributes, "TargetMode") ?? "Internal"
			if relationships.contains(id) {
				return Err(DuplicateRelationship({ path: part.path, id }))
			}
			Ok(relationships.insert(id, { kind, target, mode }))
		},
	)

is_relationship_type : Relationship, Str -> Bool
is_relationship_type = |rel, local|
	rel.kind == "${office_rel_ns}/${local}" or rel.kind == "${strict_office_rel_ns}/${local}"

relation_by_type : Str, Dict(Str, Relationship), Str -> Try(Try(Relationship, [Missing]), Reader.ReadError)
relation_by_type = |path, relationships, kind| {
	var $found = Err(Missing)
	for rel in relationships.values() {
		if is_relationship_type(rel, kind) {
			if $found.is_ok() {
				return Err(DuplicateRelationshipType({ path, kind }))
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

resolve_target : Str, Relationship -> Try(Str, Reader.ReadError)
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

read_sheet : Str, Dict(Str, Relationship), Dict(Str, Zip.Entry), ElementData -> Try(Try(Reader.Sheet, [NotWorksheet]), Reader.ReadError)
read_sheet = |path, relationships, entries, element| {
	name = attribute(element.attributes, "name") ? |_| InvalidSheet({ path, name: "" })
	rel_attr = element.attributes.find_first(|item| item.name.local == "id" and (item.name.namespace == Uri(office_rel_ns) or item.name.namespace == Uri(strict_office_rel_ns))) ? |_| InvalidSheet({ path, name })
	rel = relationships.get(rel_attr.value) ? |_| MissingRelationship({ path, id: rel_attr.value })
	if !is_relationship_type(rel, "worksheet") {
		return Ok(Err(NotWorksheet))
	}
	resolved = resolve_target(path, rel)?
	entry = entries.get(ascii_lowercase(resolved)) ? |_| MissingPart(resolved)
	visibility = match attribute(element.attributes, "state") ?? "visible" {
		"visible" => Visible
		"hidden" => Hidden
		"veryHidden" => VeryHidden
		_ => return Err(InvalidSheet({ path, name }))
	}
	Ok(Ok({ name: decode_xstring(name), path: entry.path, visibility }))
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

fold_elements : Part, Reader.Limits, NamespaceFamily, List(Str), [WorksheetGrid, AnyContainers], a, (a, ElementData -> Try(a, Reader.ReadError)) -> Try(a, Reader.ReadError)
fold_elements = |part, limits, family, names, containers, initial, step| {
	# The container is the element immediately above the nodes we deliver.
	check_worksheet = containers == WorksheetGrid
	parent_depth = names.len() - 2
	parent_name = names.get(parent_depth) ?? ""
	props : Xml.ReaderProps
	props = { max_depth: limits.max_xml_depth, max_elements: limits.max_xml_elements, max_attributes: limits.max_xml_attributes }
	wrap_xml_error = |error| XmlRead({ path: part.path, error })
	var $reader = XmlNs.reader(part.text, props) ? wrap_xml_error
	var $depth = 0.U64
	var $matched = 0.U64
	var $saw_container = Bool.False
	var $worksheet_alternate = Bool.False
	var $acc = initial
	while Bool.True {
		match $reader.next() {
			Event(Start(start), rest) => {
				matches = $depth == $matched and in_family(start.name, family) and names.get($matched) == Ok(start.name.local)
				if matches and $matched + 1 == names.len() {
					match rest.element() {
						Element(Element(item), next) => {
							$acc = step($acc, item)?
							$reader = next
						}
						Failed(error) => return Err(wrap_xml_error(error))
						_ => {
							{ line, column } = rest.location()
							return Err(wrap_xml_error(InvalidXml({ line, column, message: "expected an element after its start tag" })))
						}
					}
				} else {
					if matches {
						if check_worksheet and $matched == parent_depth {
							if $saw_container {
								return Err(InvalidContainer({ path: part.path, name: parent_name, reason: Duplicate }))
							}
							$saw_container = Bool.True
						}
						$matched = $matched + 1
					} else if $depth == 0 {
						return Err(UnexpectedRoot({ path: part.path, expected: names.first() ?? "" }))
					} else if check_worksheet and $depth == $matched and is_alternate_content(start.name) {
						if $matched == parent_depth {
							# This may wrap non-grid content such as a drawing.
							# Only require a diagnosis here when the grid is absent.
							$worksheet_alternate = Bool.True
						} else {
							return Err(UnsupportedWorksheetMarkup({ path: part.path, container: SheetData }))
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
						return Err(UnsupportedWorksheetMarkup({ path: part.path, container: Worksheet }))
					}
					return Err(InvalidContainer({ path: part.path, name: parent_name, reason: Missing }))
				}
				return Ok($acc)
			}
			Failed(error) => return Err(wrap_xml_error(error))
		}
	}
}

is_alternate_content : XmlNs.Name -> Bool
is_alternate_content = |name| name.local == "AlternateContent" and name.namespace == Uri("http://schemas.openxmlformats.org/markup-compatibility/2006")

read_row : Str, List(Str), U32, ElementData -> Try(Reader.Row, Reader.ReadError)
read_row = |path, strings, previous, row| {
	number = match attribute(row.attributes, "r") {
		Ok(raw) => {
			parsed = xml_index(raw, U32.from_str) ? |_| InvalidRow({ path, number: raw })
			if parsed == 0 or parsed > 1_048_576 {
				return Err(InvalidRow({ path, number: raw }))
			}
			parsed
		}
		Err(_) => {
			if previous == 1_048_576 {
				return Err(InvalidRow({ path, number: "" }))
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
			Element(element) if is_alternate_content(element.name) => return Err(UnsupportedWorksheetMarkup({ path, container: Row(number) }))
			_ => {}
		}
	}
	Ok({ number, cells: $cells })
}

read_cell : Str, List(Str), U32, U32, ElementData -> Try(Reader.Cell, Reader.ReadError)
read_cell = |path, strings, row, previous, element| {
	{ reference, column } = match attribute(element.attributes, "r") {
		Ok(address) => {
			coordinate = parse_reference(address) ? |_| InvalidCell({ path, reference: address, reason: Reference })
			if coordinate.row != row {
				return Err(InvalidCell({ path, reference: address, reason: Reference }))
			}
			{ reference: address, column: coordinate.column }
		}
		Err(_) => {
			next = previous + 1
			if next > 16_384 {
				return Err(InvalidCell({ path, reference: "", reason: Reference }))
			}
			{ reference: "${column_letters(next)}${row.to_str()}", column: next }
		}
	}

	style = match attribute(element.attributes, "s") {
		Ok(raw) => Style(xml_index(raw, U32.from_str) ? |_| InvalidCell({ path, reference, reason: Style }))
		Err(_) => NoStyle
	}
	var $formula = NoFormula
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
				attributes = node.attributes.map(
					|item| {
						name = match item.name.prefix {
							Prefix(prefix) => "${prefix}:${item.name.local}"
							Unprefixed => item.name.local
						}
						{ name, value: item.value }
					},
				)
				$formula = Formula({ text: text_content(node), attributes })
			}
			Element(node) if is_alternate_content(node.name) => return Err(UnsupportedWorksheetMarkup({ path, container: Cell(reference) }))
			_ => {}
		}
	}
	kind = attribute(element.attributes, "t") ?? "n"
	value = cell_value(strings, kind, $raw, $inline) ? |reason| InvalidCell({ path, reference, reason })
	Ok({ reference, column, style, value, formula: $formula })
}

cell_value : List(Str), Str, Try(Str, [Missing]), Str -> Try(Reader.Value, [Reference, Style, Value, Type, SharedStringIndex])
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
					Ok(number) if number.is_finite() => Ok(Number(value))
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
		"e" => Ok(Error(value))
		"d" => Ok(Date(value))
		_ => Err(Type)
	}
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

parse_reference : Str -> Try({ row : U32, column : U32 }, [BadReference])
parse_reference = |reference| {
	var $column = 0.U32
	var $row = 0.U32
	var $reading_row = Bool.False
	for byte in reference.to_utf8() {
		if is_digit(byte) and $column > 0 {
			$reading_row = Bool.True
			$row = $row * 10 + (byte - '0').to_u32()
			if $row > 1_048_576 {
				return Err(BadReference)
			}
		} else if !$reading_row and byte >= 'A' and byte <= 'Z' {
			$column = $column * 26 + (byte - 'A').to_u32() + 1
			if $column > 16_384 {
				return Err(BadReference)
			}
		} else {
			return Err(BadReference)
		}
	}
	if $row == 0 {
		Err(BadReference)
	} else {
		Ok({ row: $row, column: $column })
	}
}

column_letters : U32 -> Str
column_letters = |column| {
	# The worksheet column bound gives a maximum of three letters.
	var $number = column
	var $letters = List.with_capacity(3)
	while $number > 0 {
		zero_based = $number - 1
		$letters = $letters.prepend('A' + (zero_based % 26).to_u8_wrap())
		$number = zero_based // 26
	}
	Str.from_utf8_lossy($letters)
}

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

read_shared_strings : Part, Reader.Limits -> Try(List(Str), Reader.ReadError)
read_shared_strings = |part, limits| {
	props : Xml.ReaderProps
	props = { max_depth: limits.max_xml_depth, max_elements: limits.max_xml_elements, max_attributes: limits.max_xml_attributes }
	initial : SharedStringState
	initial = { depth: 0, scope: OutsideItem, text_depth: 0, text: "", value: "", wrong_root: Bool.False, strings: [] }
	read = XmlNs.fold_source(part.text, props, initial, read_shared_event) ? |error| XmlRead({ path: part.path, error })
	if read.wrong_root {
		Err(UnexpectedRoot({ path: part.path, expected: "sst" }))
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

test_sheet : Str -> Try(List(Reader.Row), Reader.ReadError)
test_sheet = |body| test_sheet_with(body, {})

test_sheet_with : Str, Reader.Limits -> Try(List(Reader.Row), Reader.ReadError)
test_sheet_with = |body, limits| test_worksheet("<s:sheetData>${body}</s:sheetData>", limits)

test_worksheet : Str, Reader.Limits -> Try(List(Reader.Row), Reader.ReadError)
test_worksheet = |body, limits| {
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
	workbook = Reader.open_with(Zip.create(parts, Fastest) ? |_| MissingWorkbook, limits)?
	sheet = workbook.sheets().first() ? |_| UnknownSheet("")
	workbook.read_rows(sheet)
}

## Sparse references, typed values, formula caches and rich text are read in file order.
expect {
	rows = test_sheet("<s:row r='3'><s:c r='B3' t='b'><s:v>1</s:v></s:c><s:c><s:f t='array' ref='C3'>SUM(1,2)</s:f><s:v>3.0</s:v></s:c></s:row><s:row><s:c t='inlineStr' s='2'><s:is><s:r><s:t> a_x000D_</s:t></s:r><s:rPh sb='0' eb='1'><s:t>ignored</s:t></s:rPh><s:r><s:t>_xD83D__xDE00__x005F_x0042_</s:t></s:r></s:is></s:c></s:row>")?
	rows == [
		{
			number: 3,
			cells: [
				{ reference: "B3", column: 2, style: NoStyle, value: Boolean(Bool.True), formula: NoFormula },
				{ reference: "C3", column: 3, style: NoStyle, value: Number("3.0"), formula: Formula({ text: "SUM(1,2)", attributes: [{ name: "t", value: "array" }, { name: "ref", value: "C3" }] }) },
			],
		},
		{ number: 4, cells: [{ reference: "A4", column: 1, style: Style(2), value: Text(" a\r😀_x0042_"), formula: NoFormula }] },
	]
}

## A reference outside Excel's column bounds returns a located error.
expect test_sheet("<s:row><s:c r='XFE1'/></s:row>") == Err(InvalidCell({ path: "separate/data.xml", reference: "XFE1", reason: Reference }))

## A shared string index outside the table returns a located error.
expect test_sheet("<s:row><s:c t='s'><s:v>42</s:v></s:c></s:row>") == Err(InvalidCell({ path: "separate/data.xml", reference: "A1", reason: SharedStringIndex }))

## Limits reject the worksheet before the parser receives its XML.
expect {
	match test_sheet_with("<s:row/>", { max_worksheet_bytes: 10 }) {
		Err(Archive(EntryTooLarge({ path: "separate/data.xml", max_bytes: 10, .. }))) => Bool.True
		_ => Bool.False
	}
}

## A valid first row cannot hide malformed XML later in the same sheet.
expect {
	match test_sheet("<s:row/><s:row><s:c></s:row>") {
		Err(XmlRead({ path: "separate/data.xml", .. })) => Bool.True
		_ => Bool.False
	}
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
	rows == [{ number: 2, cells: [{ reference: "A2", column: 1, style: Style(0), value: Number("+.50E+1"), formula: NoFormula }] }]
}

## Missing or empty non-string caches are blank. An explicit empty string cache is text.
expect {
	rows = test_sheet("<s:row><s:c t='b'><s:f>TRUE()</s:f><s:v/></s:c><s:c t='e'><s:v> </s:v></s:c><s:c t='d'/><s:c t='s'><s:v/></s:c><s:c t='str'><s:v/></s:c><s:c t='str'/><s:c t='b'><s:v>0</s:v></s:c></s:row>")?
	row = rows.first()?
	row.cells.map(|cell| cell.value) == [Blank, Blank, Blank, Blank, Text(""), Blank, Boolean(Bool.False)]
		and (row.cells.first()?.formula == Formula({ text: "TRUE()", attributes: [] }))
}

## Spreadsheet integers and numeric cell values do not accept Roc's literal syntax or non-finite doubles.
expect {
	row_error = Err(InvalidRow({ path: "separate/data.xml", number: "1_000" }))
	style_error = Err(InvalidCell({ path: "separate/data.xml", reference: "A1", reason: Style }))
	index_error = Err(InvalidCell({ path: "separate/data.xml", reference: "A1", reason: SharedStringIndex }))
	value_error = Err(InvalidCell({ path: "separate/data.xml", reference: "A1", reason: Value }))
	test_sheet("<s:row r='1_000'/>") == row_error
		and test_sheet("<s:row><s:c s='0x10'/></s:row>") == style_error
		and test_sheet("<s:row><s:c t='s'><s:v>0_0</s:v></s:c></s:row>") == index_error
		and ["1_000", "0x1.0p+0", "NaN", "INF", "1e999", "1e+", "\u(00A0)1"].all(|number| test_sheet("<s:row><s:c><s:v>${number}</s:v></s:c></s:row>") == value_error)
}

## An empty sheetData is a valid grid. A missing or duplicate grid is malformed.
expect {
	test_worksheet("<s:sheetData/>", {}) == Ok([])
		and test_worksheet("<s:row/>", {}) == Err(InvalidContainer({ path: "separate/data.xml", name: "sheetData", reason: Missing }))
		and test_worksheet("<s:sheetData><s:row/></s:sheetData><s:sheetData/>", {}) == Err(InvalidContainer({ path: "separate/data.xml", name: "sheetData", reason: Duplicate }))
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
	read_shared_strings(wrong, {}) == Err(UnexpectedRoot({ path: wrong.path, expected: "sst" }))
		and match read_shared_strings(valid, { max_xml_elements: 2 }) {
			Err(XmlRead({ error: LimitExceeded(_), .. })) => Bool.True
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
	test_worksheet(grid_wrapper, {}) == Err(UnsupportedWorksheetMarkup({ path, container: Worksheet }))
		and test_sheet("<s:row/>${row_wrapper}") == Err(UnsupportedWorksheetMarkup({ path, container: SheetData }))
		and test_sheet("<s:row r='2'><s:c r='A2'/>${cell_wrapper}</s:row>") == Err(UnsupportedWorksheetMarkup({ path, container: Row(2) }))
		and test_sheet("<s:row><s:c r='C1'><s:f>1</s:f>${cache_wrapper}</s:c></s:row>") == Err(UnsupportedWorksheetMarkup({ path, container: Cell("C1") }))
}

## Worksheet-level drawing variants and similarly named foreign markup remain skippable.
expect {
	drawing = alternate_with_fallback("<s:drawing/>")
	foreign = "<other:AlternateContent xmlns:other='urn:other'/>"
	test_worksheet("<s:sheetData>${foreign}</s:sheetData>${drawing}", {}) == Ok([])
}
