## Worksheet coordinates: Excel's grid bounds and A1 cell references. The
## reader and the writer both use these, so a bound has one home.
Coordinate :: [].{

	## The last row Excel opens, 1,048,576.
	max_row : U32
	max_row = 1_048_576

	## The last column Excel opens, XFD.
	max_column : U32
	max_column = 16_384

	## Append a decimal digit to a row number. A row number within bounds
	## times ten plus nine cannot overflow, so the bound check is exact.
	row_step : U32, U8 -> Try(U32, [OutOfRange])
	row_step = |row, digit| {
		next = Coordinate.append_digit(row, (digit - '0').to_u32())
		if (next > Coordinate.max_row) Err(OutOfRange) else Ok(next)
	}

	## The arithmetic of [Coordinate.row_step], for a digit from 0 to 9. It
	## has no annotation so that fuzz/coordinate_arithmetic proves this
	## definition with `Solve` for every value.
	append_digit = |row, digit| row * 10 + digit

	## Append a column letter, `A` to `Z`, to a column number in bijective
	## base 26. A column within bounds times 26 plus 26 cannot overflow.
	column_step : U32, U8 -> Try(U32, [OutOfRange])
	column_step = |column, letter| {
		next = Coordinate.append_letter(column, (letter - 'A').to_u32())
		if (next > Coordinate.max_column) Err(OutOfRange) else Ok(next)
	}

	## The arithmetic of [Coordinate.column_step], for a letter from 0 (`A`)
	## to 25 (`Z`). It has no annotation so that fuzz/coordinate_arithmetic
	## proves this definition with `Solve` for every value.
	append_letter = |column, letter| column * 26 + letter + 1

	## Parse an A1 reference with uppercase letters and no `$` markers.
	parse : Str -> Try({ row : U32, column : U32 }, [BadReference])
	parse = |text| {
		var $column = 0.U32
		var $row = 0.U32
		var $reading_row = Bool.False
		for byte in text.iter_utf8() {
			if byte >= '0' and byte <= '9' and $column > 0 {
				$reading_row = Bool.True
				$row = Coordinate.row_step($row, byte) ? |_| BadReference
			} else if !$reading_row and byte >= 'A' and byte <= 'Z' {
				$column = Coordinate.column_step($column, byte) ? |_| BadReference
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

	# A canonical suffix lets wide rows check the row number without parsing
	# its digits once for every cell. Keep the general parser for noncanonical
	# references, including a row number with leading zeroes.
	column_in_row : Str, U32, Str -> Try(U32, [BadReference])
	column_in_row = |text, row, suffix| {
		if !suffix.is_empty() {
			prefix = text.drop_suffix(suffix)
			width = prefix.count_utf8_bytes()
			if width >= 1 and width <= 3 and width < text.count_utf8_bytes() {
				var $column = 0.U32
				for letter in prefix.iter_utf8() {
					if letter < 'A' or letter > 'Z' {
						$column = 0
						break
					}
					$column = Coordinate.append_letter($column, (letter - 'A').to_u32())
				}
				if $column >= 1 and $column <= Coordinate.max_column {
					return Ok($column)
				}
			}
		}
		coord = Coordinate.parse(text)?
		if (coord.row == row) Ok(coord.column) else Err(BadReference)
	}

	## The letters of a one-based column: 1 is `A`, 27 is `AA`.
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

	## Append the letters of a column already checked against Excel's grid.
	append_column : List(U8), U32 -> List(U8)
	append_column = |out, column| {
		last = column - 1
		if column <= 26 {
			return out.append('A' + last.to_u8_wrap())
		}
		middle = last // 26 - 1
		second = 'A' + (middle % 26).to_u8_wrap()
		final = 'A' + (last % 26).to_u8_wrap()
		if middle < 26 {
			out.append(second).append(final)
		} else {
			first = 'A' + (middle // 26 - 1).to_u8_wrap()
			out.append(first).append(second).append(final)
		}
	}

	## The A1 reference of a one-based row and column.
	reference : { row : U32, column : U32 } -> Str
	reference = |{ row, column }| "${Coordinate.column_letters(column)}${row.to_str()}"
}

expect ["A", "B", "Z", "AA", "AB", "AZ", "BA", "ZZ", "AAA", "AAB", "XFD", "ZZZ", "AAAA"] == [1, 2, 26, 27, 28, 52, 53, 702, 703, 704, 16_384, 18_278, 18_279].map(Coordinate.column_letters)

expect Coordinate.parse("XFD1048576") == Ok({ row: 1_048_576, column: 16_384 })

expect ["XFE1", "A1048577", "A0", "A", "1", "a1", "$A$1", "A1B", "AAAAAAAAAAAAAAA1"].all(|text| Coordinate.parse(text) == Err(BadReference))

expect Coordinate.reference({ row: 7, column: 16_384 }) == "XFD7"

expect {
	columns = List.repeat({}, Coordinate.max_column.to_u64()).map_with_index(|_, index| (index + 1).to_u32_wrap())
	prefix = "prefix".to_utf8()
	columns.all(|column| Coordinate.append_column(prefix, column) == prefix.concat(Coordinate.column_letters(column).to_utf8()))
}

expect {
	cases = ["A1", "XFD1", "XFE1", "A01", "A000001", "A11", "1", "A", "A-1", "$A1", "a1", "AB0", "α1", "É1", "XFD1048576", "ZZZZ9", "XFD01048576", "XFD1048577", ""]
	[1.U32, 9, Coordinate.max_row].all(
		|row| {
			cases.all(
				|address| {
					parsed = Coordinate.parse(address)
					expected = match parsed {
						Ok(coord) if coord.row == row => Ok(coord.column)
						_ => Err(BadReference)
					}
					Coordinate.column_in_row(address, row, row.to_str()) == expected
						and Coordinate.column_in_row(address, row, "") == expected
				},
			)
		},
	)
}
