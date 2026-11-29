## CRC32 checksum calculation as used in ZIP, PNG, gzip etc. (ISO 3309 / IEEE 802.3). Other variants like CRC32C (Castagnoli) are not supported.
Crc32 :: U32.{

	## Calculate CRC32 checksum for a byte array.
	##
	## ```roc
	## Crc32.checksum("123456789".to_utf8())  # 0xCBF43926
	## Crc32.checksum([0x00])                 # 0xD202EF8D
	## Crc32.checksum([])                     # 0
	## ```
	checksum : List(U8) -> U32
	checksum = |bytes| Crc32.empty().write(bytes).finish()

	## Start a streaming CRC32 calculation.
	##
	## Use `empty`, `write`, and `finish` when you get the data in chunks,
	## e.g. when reading a large file piece by piece. Feeding the chunks
	## through `write` gives the same checksum as one `checksum` call
	## on all of the bytes at once.
	##
	## ```roc
	## Crc32.empty()
	##     .write("1234".to_utf8())
	##     .write("56789".to_utf8())
	##     .finish()  # 0xCBF43926
	## ```
	empty : () -> Crc32
	empty = || Crc32.(0xFFFFFFFF)

	## Add a chunk of bytes to a streaming CRC32 calculation.
	write : Crc32, List(U8) -> Crc32
	write = |Crc32.(state), bytes| {
		var $crc = state
		var $offset = 0
		wide_end = bytes.len().bitwise_and(0xFFFFFFFFFFFFFFF0)
		while $offset < wide_end {
			word = U128.from_le_bytes(bytes, $offset) ?? crash "CRC32 wide block is out of bounds"
			low = word.to_u64_wrap().bitwise_xor($crc.to_u64())
			high = word.shr_wrap(64).to_u64_wrap()
			$crc = table_value(15, low)
				.bitwise_xor(table_value(14, low.shr_wrap(8)))
				.bitwise_xor(table_value(13, low.shr_wrap(16)))
				.bitwise_xor(table_value(12, low.shr_wrap(24)))
				.bitwise_xor(table_value(11, low.shr_wrap(32)))
				.bitwise_xor(table_value(10, low.shr_wrap(40)))
				.bitwise_xor(table_value(9, low.shr_wrap(48)))
				.bitwise_xor(table_value(8, low.shr_wrap(56)))
				.bitwise_xor(table_value(7, high))
				.bitwise_xor(table_value(6, high.shr_wrap(8)))
				.bitwise_xor(table_value(5, high.shr_wrap(16)))
				.bitwise_xor(table_value(4, high.shr_wrap(24)))
				.bitwise_xor(table_value(3, high.shr_wrap(32)))
				.bitwise_xor(table_value(2, high.shr_wrap(40)))
				.bitwise_xor(table_value(1, high.shr_wrap(48)))
				.bitwise_xor(table_value(0, high.shr_wrap(56)))
			$offset = $offset + 16
		}
		end = bytes.len().bitwise_and(0xFFFFFFFFFFFFFFF8)
		while $offset < end {
			word = U64.from_le_bytes(bytes, $offset) ?? crash "CRC32 block is out of bounds"
			mixed = word.bitwise_xor($crc.to_u64())
			$crc = table_value(7, mixed)
				.bitwise_xor(table_value(6, mixed.shr_wrap(8)))
				.bitwise_xor(table_value(5, mixed.shr_wrap(16)))
				.bitwise_xor(table_value(4, mixed.shr_wrap(24)))
				.bitwise_xor(table_value(3, mixed.shr_wrap(32)))
				.bitwise_xor(table_value(2, mixed.shr_wrap(40)))
				.bitwise_xor(table_value(1, mixed.shr_wrap(48)))
				.bitwise_xor(table_value(0, mixed.shr_wrap(56)))
			$offset = $offset + 8
		}
		while $offset < bytes.len() {
			byte = bytes.get($offset) ?? crash "CRC32 tail is out of bounds"
			mixed = $crc.bitwise_xor(byte.to_u32())
			$crc = table_value(0, mixed.to_u64()).bitwise_xor($crc.shr_wrap(8))
			$offset = $offset + 1
		}
		Crc32.($crc)
	}

	## Finish a streaming CRC32 calculation and get the checksum.
	finish : Crc32 -> U32
	finish = |Crc32.(state)| state.bitwise_xor(0xFFFFFFFF)
}

# Each subsequent table accounts for one additional zero byte after its input byte.
table_value : U64, U64 -> U32
table_value = |table, word| crc32_table.get(table * 256 + word.bitwise_and(255)) ?? crash "CRC32 table index is out of bounds"

crc32_table : List(U32)
crc32_table = {
	# Table zero advances the input byte by eight bits. Each later table
	# advances the preceding table's corresponding value by one zero byte.
	var $table = List.with_capacity(4096)
	var $byte = 0.U32
	while $byte < 256 {
		var $crc = $byte
		var $bit = 0
		while $bit < 8 {
			shifted = $crc.shr_wrap(1)
			$crc = if $crc.bitwise_and(1) == 1 {
				shifted.bitwise_xor(0xEDB88320)
			} else {
				shifted
			}
			$bit = $bit + 1
		}
		$table = $table.append($crc)
		$byte = $byte + 1
	}
	var $index = 256.U64
	while $index < 4096 {
		previous = $table.get($index - 256) ?? crash "CRC32 previous table entry is out of bounds"
		low_byte = previous.bitwise_and(255).to_u64()
		zero_step = $table.get(low_byte) ?? crash "CRC32 base table entry is out of bounds"
		$table = $table.append(zero_step.bitwise_xor(previous.shr_wrap(8)))
		$index = $index + 1
	}
	$table
}

expect Crc32.checksum([]) == 0x00000000
expect Crc32.checksum("The quick brown fox jumps over the lazy dog".to_utf8()) == 0x414FA339
expect Crc32.checksum("123456789".to_utf8()) == 0xCBF43926
expect Crc32.checksum([0x00]) == 0xD202EF8D
expect Crc32.checksum([0xFF]) == 0xFF000000
expect Crc32.checksum([0x61]) == 0xE8B7BE43
expect Crc32.checksum([0x00, 0x00, 0x00, 0x00]) == 0x2144DF1C
expect Crc32.checksum([0xFF, 0xFF, 0xFF, 0xFF]) == 0xFFFFFFFF

# Longer multi-byte vector: bytes 0..255
expect {
	bytes : List(U8)
	bytes = List.from_iter((0..=255).iter())
	Crc32.checksum(bytes) == 0x29058C73
}

# Streaming gives the same result as a one-shot checksum
expect Crc32.empty().write("1234".to_utf8()).write("56789".to_utf8()).finish() == 0xCBF43926

# Streaming with no bytes matches checksum([])
expect Crc32.empty().finish() == 0x00000000

# Empty chunks don't affect the result
expect Crc32.empty().write([]).write("123456789".to_utf8()).write([]).finish() == 0xCBF43926

# Streaming one byte at a time
expect {
	bytes = "The quick brown fox jumps over the lazy dog".to_utf8()
	streamed = bytes.fold(Crc32.empty(), |crc32, byte| crc32.write([byte])).finish()
	streamed == 0x414FA339
}

# Splitting the 0..255 vector into uneven chunks matches the one-shot checksum
expect {
	bytes : List(U8)
	bytes = List.from_iter((0..=255).iter())
	streamed = Crc32.empty()
		.write(bytes.take_first(7))
		.write(bytes.drop_first(7).take_first(100))
		.write(bytes.drop_first(107))
		.finish()
	streamed == Crc32.checksum(bytes)
}

# The 256-entry table above is hand-copied, so verify it is internally consistent
# with the stated polynomial by regenerating entry [1] (0x77073096) from 0xEDB88320.
expect {
	polynomial : U32
	polynomial = 0xEDB88320
	entry = [0, 0, 0, 0, 0, 0, 0, 0].fold(
		1.U32,
		|c, _| {
			shifted = c.shr_wrap(1)
			if c.bitwise_and(1) == 1 {
				shifted.bitwise_xor(polynomial)
			} else {
				shifted
			}
		},
	)
	entry == 0x77073096
}

# Compare the slicing-by-sixteen, slicing-by-eight and byte paths against the independent known checksum
# under every split within multiple blocks. Dropping bytes also exercises an input
# whose underlying list storage may be unaligned.
expect {
	bytes : List(U8)
	bytes = List.from_iter((0..=255).iter())
	List.from_iter((0..=33).iter()).all(
		|position| {
			Crc32.empty()
				.write(bytes.take_first(position))
				.write(bytes.drop_first(position))
				.finish() == 0x29058C73
		},
	)
}

# Each additional table is one byte step of the preceding table with an
# input byte of zero. Check every generated entry against that recurrence.
expect {
	entries : List(U64)
	entries = List.from_iter((0..=255).iter())
	tables : List(U64)
	tables = List.from_iter((1..=15).iter())
	tables.all(
		|table| entries.all(
			|index| {
				previous = table_value(table - 1, index)
				expected = table_value(0, previous.to_u64()).bitwise_xor(previous.shr_wrap(8))
				table_value(table, index) == expected
			},
		),
	)
}
