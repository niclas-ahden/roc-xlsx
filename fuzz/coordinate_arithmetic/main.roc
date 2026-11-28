app [target] {
	fuzz: platform "https://github.com/lukewilliamboswell/roc-fuzz/releases/download/0.8.0/BUNcJDHxCd7xLVSe3WBioyXqR6tm1MqXwzwGgtnmqK43.tar.zst",
	# The package exposes only Xlsx. This second root, beside its main.roc,
	# exposes the coordinate module to this target and to nothing that the
	# package's bundle carries.
	internal: "../../package/internal.roc",
}

import fuzz.Fuzz
import fuzz.Solve
import internal.Coordinate

## The arithmetic of A1 references, proved for every value and fuzzed
## against the compiled reader code.
##
## The reader builds a row number one decimal digit at a time and a column
## one letter at a time with `Coordinate.row_step` and
## `Coordinate.column_step`, which reject the reference as soon as either
## passes the worksheet's last row or column. Their arithmetic is
## `Coordinate.append_digit` and `Coordinate.append_letter`, which have no
## annotation, so the definitions proved here are the ones the reader runs.
## By induction over a reference's characters: every accumulator a step
## sees is one a guard accepted, a step from an accepted accumulator fits
## in a `U32`, and once past a bound no further character comes back, so
## rejecting at once loses nothing.
##
##     roc test fuzz/coordinate_arithmetic/main.roc
##     roc build --fuzz fuzz/coordinate_arithmetic/main.roc --output=arithmetic
##     ./arithmetic check && ./arithmetic run corpus --time=10

max_row : Solve.Uint
max_row = Solve.num(Coordinate.max_row.to_u64())

max_column : Solve.Uint
max_column = Solve.num(Coordinate.max_column.to_u64())

## A decimal step from an accepted row number cannot overflow, and is at most
## ten times the last row plus nine.
expect Solve.prove(
	{ row: Solve.u32, digit: Solve.u32_in(0, 9) }.Solve,
	|v| v.row.lte(max_row).implies(Coordinate.append_digit(v.row, v.digit).lte(max_row * 10 + 9)),
) == Ok(Proved)

## Without the guard, the same step overflows, so the proof above is not
## vacuous.
expect Solve.prove(
	{ row: Solve.u32, digit: Solve.u32_in(0, 9) }.Solve,
	|v| Coordinate.append_digit(v.row, v.digit).gte(v.digit),
) == Ok(Crashes({ row: 429_496_729, digit: 6 }))

## A base-26 step from an accepted column cannot overflow, and is at most 26
## times the last column plus 26.
expect Solve.prove(
	{ column: Solve.u32, letter: Solve.u32_in(0, 25) }.Solve,
	|v| v.column.lte(max_column).implies(Coordinate.append_letter(v.column, v.letter).lte(max_column * 26 + 26)),
) == Ok(Proved)

## Without the guard, the same step overflows.
expect Solve.prove(
	{ column: Solve.u32, letter: Solve.u32_in(0, 25) }.Solve,
	|v| Coordinate.append_letter(v.column, v.letter).gt(v.letter),
) == Ok(Crashes({ column: 165_191_049, letter: 25 }))

## A row number past the last row stays past it whatever digit follows. The
## range is every value a step from an accepted row can make.
expect Solve.prove(
	{ row: Solve.u32, digit: Solve.u32_in(0, 9) }.Solve,
	|v| Solve.all([v.row.gt(max_row), v.row.lte(max_row * 10 + 9)]).implies(Coordinate.append_digit(v.row, v.digit).gt(max_row)),
) == Ok(Proved)

## A column past XFD stays past it whatever letter follows.
expect Solve.prove(
	{ column: Solve.u32, letter: Solve.u32_in(0, 25) }.Solve,
	|v| Solve.all([v.column.gt(max_column), v.column.lte(max_column * 26 + 26)]).implies(Coordinate.append_letter(v.column, v.letter).gt(max_column)),
) == Ok(Proved)

## The bounds are reached exactly, and one more is rejected: row 1,048,576
## is 104,857 then 6, and XFD is X, F, D.
expect Coordinate.row_step(104_857, '6') == Ok(Coordinate.max_row)
	and Coordinate.row_step(104_857, '7') == Err(OutOfRange)
	and Coordinate.column_step(0, 'X') == Ok(24)
	and Coordinate.column_step(24, 'F') == Ok(630)
	and Coordinate.column_step(630, 'D') == Ok(Coordinate.max_column)
	and Coordinate.column_step(630, 'E') == Err(OutOfRange)

## The proofs are about the terms. This target checks that the terms mean
## what the compiled steps do, guard included, and that parsing inverts
## `Coordinate.reference` exactly within the bounds and rejects everything
## outside them.
test : { row : U32, column : U32, digit : U8, letter : U8 } -> Fuzz.Outcome
test = |{ row, column, digit, letter }| {
	# Encoded inputs and their mutations bypass the generator's ranges.
	if row > 2 * Coordinate.max_row or column > 2 * Coordinate.max_column or digit > 9 or letter > 25 {
		return Fuzz.reject
	}
	row_term = Coordinate.append_digit(Solve.Uint.from_u32(row), Solve.Uint.from_u32(digit.to_u32())).eval() ?? crash "the row term crashed within its proved range"
	if Coordinate.row_step(row, '0' + digit) != guarded(row_term, Coordinate.max_row) {
		crash "the row step and its term disagree"
	}
	column_term = Coordinate.append_letter(Solve.Uint.from_u32(column), Solve.Uint.from_u32(letter.to_u32())).eval() ?? crash "the column term crashed within its proved range"
	if Coordinate.column_step(column, 'A' + letter) != guarded(column_term, Coordinate.max_column) {
		crash "the column step and its term disagree"
	}
	parsed = Coordinate.parse(Coordinate.reference({ row, column }))
	in_bounds = row >= 1 and row <= Coordinate.max_row and column >= 1 and column <= Coordinate.max_column
	if in_bounds and parsed != Ok({ row, column }) {
		crash "a reference within the bounds did not read back"
	}
	if !in_bounds and parsed != Err(BadReference) {
		crash "a reference outside the bounds was accepted"
	}
	Fuzz.keep
}

## What a step should return for a value its term computed.
guarded : U64, U32 -> Try(U32, [OutOfRange])
guarded = |value, bound| if (value > bound.to_u64()) Err(OutOfRange) else Ok(value.to_u32_wrap())

upto : U64 -> Fuzz.Generator(U64)
upto = |highest| Fuzz.u64_in(0, highest)

## Rows and columns up to twice past their bounds: within the proved range,
## and on both sides of every guard.
target = Fuzz.target_with({
	name: "coordinate-arithmetic",
	examples: [
		Fuzz.example({ name: "the last cell", revision: "1", make: || { row: 1_048_576, column: 16_384, digit: 9, letter: 25 } }),
		Fuzz.example({ name: "one past the last cell", revision: "1", make: || { row: 1_048_577, column: 16_385, digit: 0, letter: 0 } }),
		Fuzz.example({ name: "origin", revision: "1", make: || { row: 0, column: 0, digit: 0, letter: 0 } }),
	],
	generator: {
		row: Fuzz.map(upto(2 * Coordinate.max_row.to_u64()), |n| n.to_u32_wrap()),
		column: Fuzz.map(upto(2 * Coordinate.max_column.to_u64()), |n| n.to_u32_wrap()),
		digit: Fuzz.map(upto(9), |n| n.to_u8_wrap()),
		letter: Fuzz.map(upto(25), |n| n.to_u8_wrap()),
	}.Fuzz,
	test,
	show: Str.inspect,
})
