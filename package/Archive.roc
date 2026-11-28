## The OPC package layer: a ZIP archive whose parts are found by name
## without regard to ASCII case, and copied into a new archive unchanged.
## This is the only module that sees roc-zip, so its types and errors stay
## out of the public API.
import zip.Zip

Archive :: {
	bytes : List(U8),
	entries : List(Zip.Entry),
	index : Dict(PartKey, U64),
	replaced : Dict(Str, List(U8)),
	removed : Set(Str),
}.{

	## Why the ZIP container itself cannot be read or copied. Entry names are
	## the names stored in the archive.
	Problem : [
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

	OpenError : [InvalidArchive(Problem), TooManyEntries, DuplicatePart(Str), MissingPart(Str)]

	ExtractError : [InvalidArchive(Problem), TooLarge({ part : Str }), MissingPart(Str)]

	## Index a package of at most `max_entries` entries. Besides the ZIP
	## directory, this checks that the content types part is present, that no
	## two part names differ only in ASCII case, and that every entry can be
	## copied into a new archive, so [Archive.chunks] cannot fail. Only the
	## directory and local headers are read.
	open : List(U8), U64 -> Try(Archive, OpenError)
	open = |bytes, max_entries| {
		entries = Zip.entries(bytes) ? |error| InvalidArchive(problem(error))
		if entries.len() > max_entries {
			return Err(TooManyEntries)
		}
		var $index = Dict.with_capacity(entries.len())
		for entry in entries {
			# These are the only checks the ZIP writer makes on a copied entry.
			# The directory reader already rejects names that are equal bytes.
			if entry.path.is_empty() {
				return Err(InvalidArchive(EmptyEntryName))
			}
			if entry.path.count_utf8_bytes() > 65_535 {
				return Err(InvalidArchive(EntryNameTooLong(entry.path)))
			}
			key = Archive.ascii_lowercase(entry.path)
			position = $index.len()
			$index = $index.insert(PartKey.(key), position)
			# Replacing a key leaves the size unchanged.
			if $index.len() == position {
				return Err(DuplicatePart(entry.path))
			}
			# Zip.entries already checked the compressed data range. Copying a
			# stored entry additionally requires both declared sizes to agree.
			if entry.compressed_size != entry.uncompressed_size and entry.method == Stored {
				return Err(InvalidArchive(SizeMismatch(entry.path)))
			}
		}
		if !$index.contains(PartKey.("[content_types].xml")) {
			return Err(MissingPart("[Content_Types].xml"))
		}
		Ok({ bytes, entries, index: $index, replaced: Dict.empty(), removed: Set.empty() })
	}

	## The stored name of the part `name` resolves to under OPC's ASCII
	## case-insensitive comparison.
	part_name : Archive, Str -> Try(Str, [MissingPart(Str)])
	part_name = |archive, name| {
		entry = lookup(archive, name)?
		Ok(entry.path)
	}

	## Inflate a part and verify its checksum. A part that declares more than
	## `max_bytes` fails before anything is allocated for it.
	extract : Archive, Str, U64 -> Try({ part : Str, content : List(U8) }, ExtractError)
	extract = |archive, name, max_bytes| {
		entry = lookup(archive, name)?
		match archive.replaced.get(Archive.ascii_lowercase(entry.path)) {
			Ok(content) =>
				return if (content.len() > max_bytes) Err(TooLarge({ part: entry.path })) else Ok({ part: entry.path, content })
			Err(_) => {}
		}
		match Zip.extract_entry(archive.bytes, entry, { max_bytes: max_bytes }) {
			Ok(content) => Ok({ part: entry.path, content })
			Err(EntryTooLarge(_)) => Err(TooLarge({ part: entry.path }))
			Err(error) => Err(InvalidArchive(problem(error)))
		}
	}

	## The archive again, as a sequence of chunks: one per entry, in the
	## original order, with its name and compressed payload unchanged, then
	## the central directory. ZIP headers are written afresh.
	chunks : Archive -> Iter(List(U8))
	chunks = |{ bytes, entries, index, replaced, removed }| {
		mode = if replaced.is_empty() and removed.is_empty() {
			CopyAll
		} else {
			changes = bulk_changes(index, replaced, removed)
			match changes.last() {
				Ok(last) => Edited(Positioned({ changes, last: last.at }))
				Err(_) => Edited(Named({ replaced, removed }))
			}
		}
		Iter.custom(
			Writing({ at: 0, output: Zip.writer({}) }),
			Ok(entries.len() - removed.len() + 1),
			|state| match mode {
				CopyAll => copied_chunk_step(bytes, entries, state)
				Edited(edits) => match edits {
					Named(named) => edited_chunk_step(bytes, entries, named, state)
					Positioned(positioned) => positioned_chunk_step(bytes, entries, positioned, state)
				}
			},
		)
	}

	## The archive with a part's content replaced. Its name and its place in
	## the archive stay; it is compressed afresh when written.
	replace : Archive, Str, List(U8) -> Archive
	replace = |archive, name, content| {
		key = Archive.ascii_lowercase(name)
		if archive.index.contains(PartKey.(key)) and !archive.removed.contains(key) {
			{ ..archive, replaced: archive.replaced.insert(key, content) }
		} else {
			archive
		}
	}

	## The archive without a part.
	remove : Archive, Str -> Archive
	remove = |archive, name| {
		key = Archive.ascii_lowercase(name)
		if archive.index.contains(PartKey.(key)) {
			{ ..archive, removed: archive.removed.insert(key), replaced: archive.replaced.remove(key) }
		} else {
			archive
		}
	}

	## The chunks of [Archive.chunks] as one byte list.
	to_bytes : Archive -> List(U8)
	to_bytes = |source| {
		var $out = List.with_capacity(source.bytes.len())
		if source.replaced.is_empty() and source.removed.is_empty() {
			var $writer = Zip.writer({})
			for entry in source.entries {
				copied = Zip.compressed(source.bytes, entry) ?? crash "roc-xlsx bug: Archive.open checked the entry's compressed data"
				added = Zip.add($writer, Copied(copied)) ?? crash "roc-xlsx bug: Archive.open checked every entry, yet roc-zip refused to write one"
				$writer = added.writer
				$out = $out.concat(added.chunk)
			}
			return $out.concat(Zip.finish($writer))
		}
		# Most edits change only the sheet and workbook. Resolve a few
		# changes once, then only compare the next original ZIP position.
		changes = bulk_changes(source.index, source.replaced, source.removed)
		use_positions = !changes.is_empty()
		no_position = source.entries.len()
		var $change_at = 0.U64
		var $next_position = changes.first().map_ok(|item| item.at) ?? no_position
		# Keep ownership of the growing central directory across edited entries.
		var $writer = Zip.writer({})
		var $at = 0.U64
		for entry in source.entries {
			var $change = Unchanged
			if use_positions {
				if $at == $next_position {
					$change = (changes.get($change_at) ?? crash "roc-xlsx bug: missing bulk change").change
					$change_at = $change_at + 1
					$next_position = changes.get($change_at).map_ok(|item| item.at) ?? no_position
				}
			} else {
				key = Archive.ascii_lowercase(entry.path)
				if source.removed.contains(key) {
					$change = Removed
				} else {
					$change = match source.replaced.get(key) {
						Ok(content) => Replacement(content)
						Err(_) => Unchanged
					}
				}
			}
			$at = $at + 1
			match $change {
				Removed => {}
				change => {
					item = match change {
						Replacement(content) => Content({ path: entry.path, content })
						_ => Copied(Zip.compressed(source.bytes, entry) ?? crash "roc-xlsx bug: Archive.open checked the entry's compressed data")
					}
					added = Zip.add($writer, item) ?? crash "roc-xlsx bug: Archive.open checked every entry, yet roc-zip refused to write one"
					$writer = added.writer
					$out = $out.concat(added.chunk)
				}
			}
		}
		$out.concat(Zip.finish($writer))
	}

	## A new archive of the given parts, each deflated. The writer passes
	## only constant, distinct, non-empty names.
	create : List({ path : Str, content : List(U8) }) -> List(U8)
	create = |parts|
		match Zip.create(parts, Balanced) {
			Ok(archive) => archive
			Err(_) => crash "roc-xlsx bug: the archive paths are constants, yet roc-zip refused one"
		}

	## Render and compress each new part before advancing to the next one.
	## The names have already been checked, so only rendering can fail.
	create_streamed : Iter(Try({ path : Str, content : List(U8) }, err)) -> Try(List(U8), err)
	create_streamed = |parts| {
		var $writer = Zip.writer({ compression: Balanced })
		var $out = []
		for part in parts {
			written = Zip.add($writer, Content(part?)) ?? crash "roc-xlsx bug: the archive paths are constants, yet roc-zip refused one"
			$writer = written.writer
			$out = $out.concat(written.chunk)
		}
		Ok($out.concat(Zip.finish($writer)))
	}

	## Fold ASCII letters to lowercase, as OPC compares part names and
	## Excel compares sheet names.
	ascii_lowercase : Str -> Str
	ascii_lowercase = |text| {
		bytes = text.to_utf8()
		if bytes.any(|b| b >= 'A' and b <= 'Z') {
			Str.from_utf8_lossy(bytes.map(|b| if (b >= 'A' and b <= 'Z') b + 32 else b))
		} else {
			text
		}
	}
}

ChunkState : [Writing({ at : U64, output : Zip.Writer }), Written]

# Keep the copied-only writer step separate from the content/replacement arm.
copied_chunk_step : List(U8), List(Zip.Entry), ChunkState -> Try((List(U8), ChunkState), [NoMore])
copied_chunk_step = |bytes, entries, state|
	match state {
		Writing({ at, output }) =>
			match entries.get(at) {
				Ok(entry) => {
					copied = Zip.compressed(bytes, entry) ?? crash "roc-xlsx bug: Archive.open checked the entry's compressed data"
					added = Zip.add(output, Copied(copied)) ?? crash "roc-xlsx bug: Archive.open checked every entry, yet roc-zip refused to write one"
					Ok((added.chunk, Writing({ at: at + 1, output: added.writer })))
				}
				Err(_) => Ok((Zip.finish(output), Written))
			}
		Written => Err(NoMore)
	}

edited_chunk_step : List(U8), List(Zip.Entry), { replaced : Dict(Str, List(U8)), removed : Set(Str) }, ChunkState -> Try((List(U8), ChunkState), [NoMore])
edited_chunk_step = |bytes, entries, { replaced, removed }, state|
	match state {
		Writing({ at, output }) => {
			var $at = at
			while !removed.is_empty() and $at < entries.len() and removed.contains(key_at(entries, $at)) {
				$at = $at + 1
			}
			match entries.get($at) {
				Ok(entry) => {
					replacement = if (replaced.is_empty()) Err(Missing) else replaced.get(Archive.ascii_lowercase(entry.path))
					item = match replacement {
						Ok(content) => Content({ path: entry.path, content })
						Err(_) => Copied(Zip.compressed(bytes, entry) ?? crash "roc-xlsx bug: Archive.open checked the entry's compressed data")
					}
					match Zip.add(output, item) {
						Ok(added) => Ok((added.chunk, Writing({ at: $at + 1, output: added.writer })))
						Err(_) => crash "roc-xlsx bug: Archive.open checked every entry, yet roc-zip refused to write one"
					}
				}
				_ => Ok((Zip.finish(output), Written))
			}
		}
		Written => Err(NoMore)
	}

# Resolve at most eight changes up front. Keeping the existing iterator state
# lets the copy step handle every entry after the final change directly.
positioned_chunk_step : List(U8), List(Zip.Entry), { changes : List({ at : U64, change : BulkChange }), last : U64 }, ChunkState -> Try((List(U8), ChunkState), [NoMore])
positioned_chunk_step = |bytes, entries, { changes, last }, state|
	match state {
		Writing({ at, output }) if at <= last => {
			var $at = at
			for item in changes {
				if item.at > $at {
					break
				}
				if item.at == $at {
					match item.change {
						Removed => {
							$at = $at + 1
						}
						Replacement(content) => {
							entry = entries.get($at) ?? crash "roc-xlsx bug: missing resolved entry"
							added = Zip.add(output, Content({ path: entry.path, content })) ?? crash "roc-xlsx bug: Archive.open checked every entry, yet roc-zip refused to write one"
							return Ok((added.chunk, Writing({ at: $at + 1, output: added.writer })))
						}
						Unchanged => break
					}
				}
			}
			copied_chunk_step(bytes, entries, Writing({ at: $at, output }))
		}
		_ => copied_chunk_step(bytes, entries, state)
	}

# Keep the normalized path as the key. Feed common short path lengths to the
# hasher in fixed-width pieces while preserving full string equality.
PartKey :: Str.{
	is_eq : PartKey, PartKey -> Bool
	is_eq = |PartKey.(left), PartKey.(right)| left == right

	to_hash : PartKey, Hasher -> Hasher
	to_hash = |PartKey.(path), hasher| {
		length = path.count_utf8_bytes()
		if length < 16 or length > 23 {
			return path.to_hash(hasher)
		}
		bytes = path.to_utf8()
		first = U128.from_le_bytes(bytes, 0) ?? crash "roc-xlsx bug: short path prefix out of bounds"
		last = U64.from_le_bytes(bytes, length - 8) ?? crash "roc-xlsx bug: short path suffix out of bounds"
		# The first suffix byte is already in the prefix. Store the length there.
		suffix = last.bitwise_and(0xFFFF_FFFF_FFFF_FF00).bitwise_or(length)
		hasher.write_u128(first).write_u64(suffix)
	}
}

# Keep the preparation bounded. Larger sets already have hashed lookups.
BulkChange : [Replacement(List(U8)), Removed, Unchanged]

bulk_changes : Dict(PartKey, U64), Dict(Str, List(U8)), Set(Str) -> List({ at : U64, change : BulkChange })
bulk_changes = |index, replaced, removed| {
	count = replaced.len() + removed.len()
	if count > 8 {
		return []
	}
	replacements = replaced.to_list().keep_oks(|(key, content)| index.get(PartKey.(key)).map_ok(|at| { at, change: Replacement(content) }))
	removals = removed.to_list().keep_oks(|key| index.get(PartKey.(key)).map_ok(|at| { at, change: Removed }))
	changes = replacements.concat(removals)
	if (changes.len() == count) changes.sort_by(|item| item.at) else []
}

lookup : Archive, Str -> Try(Zip.Entry, [MissingPart(Str)])
lookup = |archive, name| {
	missing = MissingPart(name)
	key = Archive.ascii_lowercase(name)
	if archive.removed.contains(key) {
		return Err(missing)
	}
	at = archive.index.get(PartKey.(key)) ? |_| missing
	archive.entries.get(at).map_err(|_| missing)
}

key_at : List(Zip.Entry), U64 -> Str
key_at = |entries, at|
	match entries.get(at) {
		Ok(entry) => Archive.ascii_lowercase(entry.path)
		Err(_) => ""
	}

# Declared sizes are checked by the caller of Zip.extract_entry, which maps
# EntryTooLarge to a limit before this sees it.
problem : Zip.ExtractError -> Archive.Problem
problem = |error|
	match error {
		InvalidSignature => NotZip
		TruncatedArchive => Truncated
		InvalidFilename => UndecodableEntryName
		DuplicatePath(path) => DuplicateEntry(path)
		CompressionNotSupported(method) => UnsupportedCompression(method)
		InvalidCompressedData(path) => CorruptData(path)
		SizeMismatch({ path, .. }) => SizeMismatch(path)
		EntryTooLarge({ path, .. }) => SizeMismatch(path)
		CrcMismatch({ path, .. }) => ChecksumMismatch(path)
	}

## The content types part is found whatever its case, and repacking keeps every part.
expect {
	bytes = Zip.create([{ path: "[content_types].XML", content: "<Types/>".to_utf8() }], None)?
	archive = Archive.open(bytes, 8)?
	Zip.extract(Archive.to_bytes(archive))? == Zip.extract(bytes)? and archive.part_name("[Content_Types].xml") == Ok("[content_types].XML")
}

## Chunks preserve each local record and emit the central directory last.
expect {
	parts = [
		{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() },
		{ path: "compressed.bin", content: List.repeat(42.U8, 512) },
		{ path: "stored.bin", content: [1, 2, 3] },
	]
	bytes = Archive.create(parts)
	archive = Archive.open(bytes, 8)?
	entries = Zip.entries(bytes)?
	var $writer = Zip.writer({})
	var $expected = []
	for entry in entries {
		added = Zip.add($writer, Copied(Zip.compressed(bytes, entry)?))?
		$expected = $expected.append(added.chunk)
		$writer = added.writer
	}
	expected = $expected.append(Zip.finish($writer))
	chunks = archive.chunks()
	initial_len = chunks.len_if_known()
	match chunks.next() {
		One({ item, rest }) => {
			whole = archive.to_bytes()
			initial_len == Ok(4)
				and expected.first() == Ok(item)
				and rest.len_if_known() == Ok(3)
				and List.from_iter(rest) == expected.drop_first(1)
				and expected.fold([], List.concat) == whole
				and Zip.extract(whole)? == parts
		}
		_ => Bool.False
	}
}

expect {
	archive = Archive.create([{ path: "text.txt", content: "not an XLSX".to_utf8() }])
	Archive.open(archive, 8).map_ok(|_| {}) == Err(MissingPart("[Content_Types].xml"))
}

## Names that differ only in ASCII case are one OPC part, so a second is refused.
expect {
	archive = Archive.create([{ path: "[Content_Types].xml", content: [] }, { path: "A.xml", content: [] }, { path: "a.xml", content: [] }])
	Archive.open(archive, 8).map_ok(|_| {}) == Err(DuplicatePart("a.xml"))
		and Archive.open(archive, 2).map_ok(|_| {}) == Err(TooManyEntries)
}

## Copy validation rejects inconsistent stored sizes after the ZIP directory
## and OPC duplicate checks, even for parts that are never extracted.
expect {
	parts = [{ path: "[Content_Types].xml", content: [] }, { path: "A.bin", content: [1] }]
	bytes = Zip.create(parts, None)?
	# The last central record has a 46-byte header and a 5-byte name,
	# immediately before the 22-byte end record. Sizes start at 20 and 24.
	last_central = bytes.len() - 22 - 46 - 5
	bad_size = bytes.set(last_central + 24, 2)?
	bad_range = bad_size.set(last_central + 23, 64)?
	bad_local = bad_size.set(0, 0)?
	duplicate = Zip.create(parts.append({ path: "a.bin", content: [1] }), None)?
	bad_duplicate = duplicate.set(duplicate.len() - 22 - 46 - 5 + 24, 2)?
	Archive.open(bytes, 8).is_ok()
		and Archive.open(bad_size, 8).map_ok(|_| {}) == Err(InvalidArchive(SizeMismatch("A.bin")))
		and Archive.open(bad_size, 1).map_ok(|_| {}) == Err(TooManyEntries)
		and Archive.open(bad_range, 1).map_ok(|_| {}) == Err(InvalidArchive(Truncated))
		and Archive.open(bad_local, 8).map_ok(|_| {}) == Err(InvalidArchive(NotZip))
		and Archive.open(bad_duplicate, 8).map_ok(|_| {}) == Err(DuplicatePart("a.bin"))
}

## Replaced parts are written afresh in place and removed parts are left out.
expect {
	parts = [{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() }, { path: "a.xml", content: [1] }, { path: "b.xml", content: [2] }]
	archive = Archive.open(Archive.create(parts), 8)?
	edited = archive.replace("A.XML", [3, 4]).remove("b.xml").replace("missing.xml", [5])
	Zip.extract(edited.to_bytes())? == [{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() }, { path: "a.xml", content: [3, 4] }]
		and List.from_iter(edited.chunks()).len() == 3
		and edited.extract("a.xml", 8).map_ok(|found| found.content) == Ok([3, 4])
		and edited.extract("b.xml", 8).map_ok(|_| {}) == Err(MissingPart("b.xml"))
		and edited.part_name("b.xml") == Err(MissingPart("b.xml"))
}

## A part over its size limit is refused before it is inflated.
expect {
	archive = Archive.open(Archive.create([{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() }]), 8)?
	archive.extract("[content_types].xml", 7) == Err(TooLarge({ part: "[Content_Types].xml" }))
		and archive.extract("[content_types].xml", 8).map_ok(|found| found.part) == Ok("[Content_Types].xml")
}

## Bulk and streamed writes preserve replacement order and skipped entries.
expect {
	parts = [
		{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() },
		{ path: "A.XML", content: [1] },
		{ path: "B.xml", content: [2] },
		{ path: "C.xml", content: [3] },
	]
	archive = Archive.open(Archive.create(parts), 8)?
	edited = archive.replace("a.xml", [4]).remove("A.XML").replace("a.xml", [5]).remove("A.xml").replace("b.XML", [6, 7])
	whole = edited.to_bytes()
	streamed = edited.chunks().fold(List.with_capacity(whole.len()), List.concat)
	extracted = Zip.extract(whole)?
	whole == streamed
		and extracted == [{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() }, { path: "B.xml", content: [6, 7] }, { path: "C.xml", content: [3] }]
		and edited.extract("b.XML", 1) == Err(TooLarge({ part: "B.xml" }))
		and edited.extract("a.xml", 8) == Err(MissingPart("a.xml"))
		and archive.extract("A.xml", 8) == Ok({ part: "A.XML", content: [1] })
}

## Resolve changes in the original directory order, including replacement
## overwritten by a second edit and removal between replaced entries.
expect {
	parts = [
		{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() },
		{ path: "A.XML", content: [1] },
		{ path: "Opaques/Unchanged.bin", content: [2] },
		{ path: "Removed.bin", content: [3] },
		{ path: "B.xml", content: [4] },
	]
	archive = Archive.open(Archive.create(parts), 8)?
	edited = archive.replace("b.XML", [7]).replace("a.xml", [9]).replace("B.xml", [8]).remove("removed.bin").replace("Removed.bin", [5])
	twice = archive.replace("b.XML", [7]).replace("a.xml", [9])
	whole = edited.to_bytes()
	expected = [parts.first()?, { path: "A.XML", content: [9] }, { path: "Opaques/Unchanged.bin", content: [2] }, { path: "B.xml", content: [8] }]
	Zip.extract(whole) == Ok(expected)
		and whole == edited.chunks().fold(List.with_capacity(whole.len()), List.concat)
		and twice.to_bytes() == twice.chunks().fold([], List.concat)
}

## Exactly eight edits can skip consecutive, leading and trailing entries.
expect {
	parts = [{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() }].concat(
		List.repeat({}, 9).map_with_index(|_, at| { path: "Part${(at + 1).to_str()}.bin", content: [at.to_u8_wrap()] }),
	)
	archive = Archive.open(Archive.create(parts), 20)?
	removed = ["[content_types].xml", "Part1.bin", "Part2.bin", "Part4.bin", "Part5.bin", "Part8.bin", "Part9.bin"]
	edited = removed.fold(archive, |state, path| state.remove(path)).replace("pArT3.BIN", [17])
	expected = Iter.custom(
		Writing({ at: 0, output: Zip.writer({}) }),
		Ok(4),
		|state| edited_chunk_step(edited.bytes, edited.entries, { replaced: edited.replaced, removed: edited.removed }, state),
	)
	chunks = edited.chunks()
	chunks.len_if_known() == Ok(4)
		and List.from_iter(chunks) == List.from_iter(expected)
		and Zip.extract(edited.to_bytes())? == [
			{ path: "Part3.bin", content: [17] },
			{ path: "Part6.bin", content: [5] },
			{ path: "Part7.bin", content: [6] },
		]
}

## Larger edit sets retain the original bulk lookup and streaming bytes.
expect {
	parts = [{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() }].concat(
		List.repeat({}, 12).map_with_index(|_, index| { path: "Part".concat(index.to_str()).concat(".bin"), content: [1] }),
	)
	archive = Archive.open(Archive.create(parts), 20)?
	edited = parts.drop_first(1).fold(archive, |state, part| state.replace(part.path, [2]))
	edited.to_bytes() == edited.chunks().fold([], List.concat)
		and Zip.extract(edited.to_bytes()) == Ok([parts.first()?].concat(parts.drop_first(1).map(|part| { ..part, content: [2] })))
}

## Path lookups preserve their spelling through every short hash length.
expect {
	parts = List.repeat({}, 10).map_with_index(
		|_, at| { path: "A".concat(Str.from_utf8_lossy(List.repeat('p', 14 + at))), content: [at.to_u8_wrap()] },
	)
	types = { path: "[Content_Types].xml", content: [] }
	zipped = Zip.create([types].concat(parts), None)?
	opened = Archive.open(zipped, 20)?
	original = parts.get(6)?
	alias = { ..original, path: Archive.ascii_lowercase(original.path) }
	duplicate = Zip.create([types].concat(parts).append(alias), None)?
	parts.all(|part| opened.extract(Archive.ascii_lowercase(part.path), 1) == Ok({ part: part.path, content: part.content }))
		and Archive.open(duplicate, 20).map_ok(|_| {}) == Err(DuplicatePart(alias.path))
}
