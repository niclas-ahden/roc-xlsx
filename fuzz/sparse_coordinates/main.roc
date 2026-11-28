app [target] {
	fuzz: platform "https://github.com/lukewilliamboswell/roc-fuzz/releases/download/0.8.0/BUNcJDHxCd7xLVSe3WBioyXqR6tm1MqXwzwGgtnmqK43.tar.zst",
	xlsx: "../../package/main.roc",
	zip: "https://github.com/lukewilliamboswell/roc-zip/releases/download/0.3.0-rc5/2q3JUnEiL7N5i3cCNq4keScCxg8jgnLxVPJydRnXrr5L.tar.zst",
}

import fuzz.Fuzz
import fuzz.Model
import xlsx.Xlsx
import zip.Zip

## Sparse worksheet coordinates, checked against a reference model.
##
## A worksheet's grid is a sequence of `<row>` and `<c>` elements, each with
## an explicit `r` attribute or none. An omitted row number is one more than
## the previous row's, and an omitted cell reference is one column right of
## the previous cell in the same row. The model predicts, from the sequence
## alone, the coordinates the reader returns or the first located error:
##
## - a row number outside 1 to 1,048,576, or an omitted one after row
##   1,048,576, fails as that row;
## - a cell reference outside A to XFD and rows 1 to 1,048,576, naming
##   another row than its own, or an omitted one after column XFD, fails as
##   that cell;
## - under `Strict` order, as ECMA-376 and Excel require, a row number must
##   exceed the previous row's and a column the previous cell's in its row.
##
## The model never parses a reference: it renders the numbers it chose, so
## it cannot share the reader's parser.
##
##     roc test fuzz/sparse_coordinates/main.roc
##     roc build --fuzz fuzz/sparse_coordinates/main.roc --output=sparse
##     ./sparse check && ./sparse run corpus --time=10
##
## `roc test` searches every sequence of four elements over a small world.
## The fuzz target decodes bytes into up to 48 elements whose numbers sit on
## and around the bounds and the previous coordinates.

# ── Adapter: every call into roc-xlsx is in this section. ────────────────

## What the reader returned for a grid, in the model's terms.
read_grid : Str -> Result
read_grid = |sheet_data| {
	match read_rows(workbook_bytes(sheet_data)) {
		Ok(rows) => Read(rows.map(|row| { row: row.number, cells: row.cells.map(|cell| { column: cell.column, reference: Xlsx.cell_reference({ row: row.number, column: cell.column }) }) }))
		Err(Rows(InvalidRow({ number, .. }))) => Fails(Row(number))
		Err(Rows(InvalidCell({ reference, reason: Reference, .. }))) => Fails(Cell(reference))
		Err(other) => Unexpected(Str.inspect(other))
	}
}

read_rows : List(U8) -> Try(List(Xlsx.Row), [Open(Xlsx.OpenError), SheetNotFound(Str), Rows(Xlsx.RowsError)])
read_rows = |bytes| {
	workbook = Xlsx.open(bytes, {}) ? Open
	sheet = workbook.sheet("Data")?
	sheet.read_rows().map_err(|error| Rows(error))
}

# ── The reference model. ─────────────────────────────────────────────────

max_row : U32
max_row = 1_048_576

max_column : U32
max_column = 16_384

## One grid element. A given cell reference holds the numbers the model
## renders into its `r` attribute.
Token : [Row([Given(U32), Omitted]), Cell([Given({ column : U32, row : U32 }), Omitted])]

Coordinates : List({ row : U32, cells : List({ column : U32, reference : Str }) })

## Read coordinates or a located error: the attribute as written, or the
## coordinate the reader computed for an omitted one.
Result : [Read(Coordinates), Fails([Row(Str), Cell(Str)]), Unexpected(Str)]

Prediction : { result : [Read(Coordinates), Fails([Row([Given(Str), Computed(Str)]), Cell([Given(Str), Computed(Str)])])], row : U32, column : U32 }

Order : [Strict, AsRead]

## The coordinates of a grid, and the row and column an omitted attribute
## would continue from.
predict : Order, List(Token) -> Prediction
predict = |order, tokens| {
	var $rows = []
	var $row = 0.U32
	var $column = 0.U32
	for token in tokens {
		match token {
			Row(Given(number)) => {
				if number == 0 or number > max_row or (order == Strict and !$rows.is_empty() and number <= $row) {
					return { result: Fails(Row(Given(number.to_str()))), row: $row, column: $column }
				}
				$row = number
				$column = 0
				$rows = $rows.append({ row: number, cells: [] })
			}
			Row(Omitted) => {
				if $row == max_row {
					return { result: Fails(Row(Computed((max_row.to_u64() + 1).to_str()))), row: $row, column: $column }
				}
				$row = $row + 1
				$column = 0
				$rows = $rows.append({ row: $row, cells: [] })
			}
			Cell(cell) if !$rows.is_empty() => {
				column = match cell {
					Given(given) => {
						text = reference_text(given)
						if given.column == 0 or given.column > max_column or given.row != $row or (order == Strict and given.column <= $column) {
							return { result: Fails(Cell(Given(text))), row: $row, column: $column }
						}
						given.column
					}
					Omitted => {
						if $column == max_column {
							return { result: Fails(Cell(Computed(reference_text({ column: max_column + 1, row: $row })))), row: $row, column: $column }
						}
						$column + 1
					}
				}
				$column = column
				$rows = match $rows.last() {
					Ok(last) => $rows.drop_last(1).append({ ..last, cells: last.cells.append({ column, reference: reference_text({ column, row: $row }) }) })
					Err(_) => $rows
				}
			}
			# A cell before the first row is not part of the grid.
			Cell(_) => {}
		}
	}
	{ result: Read($rows), row: $row, column: $column }
}

## The model's spelling of a reference: bijective base-26 letters, then the
## decimal row. Column 0 has no letters and row 0 is "0", both invalid.
reference_text : { column : U32, row : U32 } -> Str
reference_text = |{ column, row }| "${letters(column)}${row.to_str()}"

letters : U32 -> Str
letters = |column|
	if column == 0 {
		""
	} else {
		"${letters((column - 1) // 26)}${Str.from_utf8_lossy(['A' + ((column - 1) % 26).to_u8_wrap()])}"
	}

## The prediction in the reader's spelling.
expected : Order, List(Token) -> Result
expected = |order, tokens|
	match predict(order, tokens).result {
		Read(rows) => Read(rows)
		Fails(Row(Given(text))) => Fails(Row(text))
		Fails(Row(Computed(text))) => Fails(Row(text))
		Fails(Cell(Given(text))) => Fails(Cell(text))
		Fails(Cell(Computed(text))) => Fails(Cell(text))
	}

## The `<sheetData>` content of a grid. Cells before the first row are left
## out, as the model leaves them out.
sheet_data : List(Token) -> Str
sheet_data = |tokens| {
	var $xml = ""
	var $open = Bool.False
	for token in tokens {
		match token {
			Row(attribute) => {
				close = if ($open) "</row>" else ""
				opening = match attribute {
					Given(number) => "<row r='${number.to_str()}'>"
					Omitted => "<row>"
				}
				$xml = "${$xml}${close}${opening}"
				$open = Bool.True
			}
			Cell(Given(given)) if $open => {
				$xml = "${$xml}<c r='${reference_text(given)}'/>"
			}
			Cell(Omitted) if $open => {
				$xml = "${$xml}<c/>"
			}
			Cell(_) => {}
		}
	}
	if ($open) "${$xml}</row>" else $xml
}

sheet_ns : Str
sheet_ns = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

office_ns : Str
office_ns = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

## A one-sheet workbook around the grid, stored uncompressed.
workbook_bytes : Str -> List(U8)
workbook_bytes = |grid| {
	relationships = "http://schemas.openxmlformats.org/package/2006/relationships"
	parts = [
		{ path: "[Content_Types].xml", content: "<Types xmlns='http://schemas.openxmlformats.org/package/2006/content-types'/>".to_utf8() },
		{ path: "_rels/.rels", content: "<Relationships xmlns='${relationships}'><Relationship Id='r1' Type='${office_ns}/officeDocument' Target='xl/workbook.xml'/></Relationships>".to_utf8() },
		{ path: "xl/workbook.xml", content: "<workbook xmlns='${sheet_ns}' xmlns:r='${office_ns}'><sheets><sheet name='Data' sheetId='1' r:id='r1'/></sheets></workbook>".to_utf8() },
		{ path: "xl/_rels/workbook.xml.rels", content: "<Relationships xmlns='${relationships}'><Relationship Id='r1' Type='${office_ns}/worksheet' Target='worksheets/sheet1.xml'/></Relationships>".to_utf8() },
		{ path: "xl/worksheets/sheet1.xml", content: "<worksheet xmlns='${sheet_ns}'><sheetData>${grid}</sheetData></worksheet>".to_utf8() },
	]
	Zip.create(parts, None) ?? crash "workbook_bytes: the part names are valid"
}

# ── The machine. ─────────────────────────────────────────────────────────

World : { tokens : List(Token), actual : Result }

## Whether the reader enforces the order ECMA-376 requires. It does not: it
## reads rows and cells in file order whatever their numbers, so the target
## compares it with the `AsRead` model. The `Strict` search below shows the
## shortest grid where the two part.
reader_order : Order
reader_order = AsRead

machine : Order, (World -> List(Token)) -> Model.Machine(World, Token)
machine = |order, actions| {
	init: { tokens: [], actual: Read([]) },
	actions,
	step: |world, token| {
		tokens = world.tokens.append(token)
		{ tokens, actual: read_grid(sheet_data(tokens)) }
	},
	rules: [
		Model.always("the reader returns the predicted coordinates or error", |world| world.actual == expected(order, world.tokens)),
		Model.sometimes("an omitted row number follows a gap", |world| gap_then_omitted(world.tokens)),
		Model.sometimes("an omitted cell reference follows a given one", |world| given_then_omitted_cell(world.tokens)),
		Model.sometimes("the row after row 1,048,576 fails", |world| predict(order, world.tokens).result == Fails(Row(Computed("1048577")))),
		Model.sometimes(
			"the cell after column XFD fails",
			|world| match predict(order, world.tokens).result {
				Fails(Cell(Computed(_))) => Bool.True
				_ => Bool.False
			},
		),
		Model.sometimes(
			"a cell names another row",
			|world| match world.tokens.last() {
				Ok(Cell(Given(given))) => given.row != predict(order, world.tokens.drop_last(1)).row
				_ => Bool.False
			},
		),
		Model.sometimes("an element repeats or goes back", |world| predict(Strict, world.tokens).result != predict(AsRead, world.tokens).result),
	],
}

gap_then_omitted : List(Token) -> Bool
gap_then_omitted = |tokens|
	match tokens {
		[.., Row(Given(number)), Row(Omitted)] => number > 1
		_ => Bool.False
	}

given_then_omitted_cell : List(Token) -> Bool
given_then_omitted_cell = |tokens|
	match tokens {
		[.., Cell(Given(_)), Cell(Omitted)] => Bool.True
		_ => Bool.False
	}

## The small world: at most five elements; rows at the first two and the
## last row, and either side of the bounds; cells at the first and last
## columns and either side of the bounds, and one reference that names the
## next row. A grid that fails ends the sequence.
small_world : Order -> (World -> List(Token))
small_world = |order| |world| {
	prediction = predict(order, world.tokens)
	if world.tokens.len() >= 5 or !is_read(prediction.result) {
		[]
	} else {
		rows = [Row(Omitted), Row(Given(1)), Row(Given(2)), Row(Given(max_row)), Row(Given(0)), Row(Given(max_row + 1))]
		if world.tokens.is_empty() {
			rows
		} else {
			row = prediction.row
			rows.concat([Cell(Omitted), Cell(Given({ column: 1, row })), Cell(Given({ column: max_column, row })), Cell(Given({ column: 1, row: row + 1 })), Cell(Given({ column: 0, row })), Cell(Given({ column: max_column + 1, row }))])
		}
	}
}

is_read : [Read(a), Fails(b)] -> Bool
is_read = |result|
	match result {
		Read(_) => Bool.True
		Fails(_) => Bool.False
	}

## Every grid of up to four elements in the small world reads as predicted.
expect {
	Model.check(machine(AsRead, small_world(AsRead)), { depth: 6 }) == { verdict: Holds(Exhausted), states: 16_579, depth: 5 }
}

## The reader does not enforce row order. The shortest grid where it and the
## strict model part is `<row/><row r='1'/>`, which reads as row 1 twice.
expect {
	search = Model.check(machine(Strict, small_world(Strict)), { depth: 6 })
	search.verdict == Violated({ rule: "the reader returns the predicted coordinates or error", trace: [Row(Omitted), Row(Given(1))] })
}

## Nor column order: `<row r='1'><c r='B1'/><c r='A1'/><c/></row>` reads as
## columns B, A and B again, where the strict model fails at A1.
expect {
	tokens = [Row(Given(1)), Cell(Given({ column: 2, row: 1 })), Cell(Given({ column: 1, row: 1 })), Cell(Omitted)]
	read_grid(sheet_data(tokens)) == expected(AsRead, tokens)
		and expected(AsRead, tokens) == Read([{ row: 1, cells: [{ column: 2, reference: "B1" }, { column: 1, reference: "A1" }, { column: 2, reference: "B1" }] }])
		and expected(Strict, tokens) == Fails(Cell("A1"))
}

# ── The fuzz target. ─────────────────────────────────────────────────────

row_values : List(U32)
row_values = [0, 1, 2, 3, max_row - 1, max_row, max_row + 1]

column_values : List(U32)
column_values = [0, 1, 2, 26, 27, 702, 703, max_column - 1, max_column, max_column + 1]

## Two bytes per element, up to 48 elements. The numbers are bounds, small
## gaps after the previous coordinate, or the previous coordinate itself, so
## each byte pair decodes the same whatever follows it.
decode : List(U8) -> List(Token)
decode = |bytes| {
	var $tokens = []
	var $at = 0.U64
	while $at + 1 < bytes.len() and $tokens.len() < 48 {
		kind = bytes.get($at) ?? 0
		pick = (bytes.get($at + 1) ?? 0).to_u64()
		cursor = predict(AsRead, $tokens)
		token = match kind % 8 {
			0 => Row(Omitted)
			1 => Row(Given(cursor.row + 1 + (pick % 4).to_u32_wrap()))
			2 => Row(Given(row_values.get(pick % row_values.len()) ?? cursor.row))
			3 => Row(Given(if (pick % 2 == 0) cursor.row else cursor.row - (if (cursor.row > 0) 1 else 0)))
			4 => Cell(Omitted)
			5 => Cell(Given({ column: cursor.column + 1 + (pick % 4).to_u32_wrap(), row: cursor.row }))
			6 => Cell(Given({ column: column_values.get(pick % column_values.len()) ?? cursor.column, row: cursor.row }))
			_ => Cell(Given({ column: cursor.column + 1, row: row_values.get(pick % row_values.len()) ?? cursor.row }))
		}
		$tokens = $tokens.append(token)
		$at = $at + 2
	}
	$tokens
}

## Any element can follow any other on a decoded path.
everything : World -> List(Token)
everything = |_| []

## Declared paths that reach every goal between them. A failure ends what a
## path can reach, so each failure has its own path.
paths : List({ name : Str, bytes : List(U8) })
paths = [
	# <row r='1'><c r='A1'/><c/></row><row r='3'/><row/><row r='4'/><row r='4'><c r='A0'/>
	{ name: "gaps, repeats and another row", bytes: [2, 1, 5, 0, 4, 0, 1, 1, 0, 0, 3, 0, 7, 0] },
	# <row r='1048576'/><row/>
	{ name: "past the last row", bytes: [2, 5, 0, 0] },
	# <row r='1'><c r='XFD1'/><c/>
	{ name: "past the last column", bytes: [2, 1, 6, 8, 4, 0] },
]

## The declared paths break no rule and reach every goal between them.
expect {
	subject = machine(reader_order, everything)
	runs = paths.map(|path| Model.apply(subject, decode(path.bytes)))
	reached = runs.map(|run| run.reached).join()
	runs.all(|run| run.verdict == Completed) and Model.goals(subject).all(|goal| reached.contains(goal))
}

target = Model.path_target({
	name: "sparse-coordinates",
	machine: machine(reader_order, everything),
	decode,
	examples: paths.map(|path| Fuzz.example({ name: path.name, revision: "1", make: || path.bytes })),
})
