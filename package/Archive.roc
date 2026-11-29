## The OPC package layer: a ZIP archive whose parts are found by name
## without regard to ASCII case, and copied into a new archive unchanged.
## This is the only module that sees roc-zip, so its types and errors stay
## out of the public API.
import zip.Zip

Archive :: {
	bytes : List(U8),
	directory : Zip.AsciiCaselessDirectory,
	replaced : Dict(U64, List(U8)),
	removed : Set(U64),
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
		match Zip.read_ascii_caseless_offset_directory(bytes, copyability) {
			Ok({ directory, validation }) => finish_observed(bytes, max_entries, directory, validation)
			Err(CannotRead(error)) => Err(InvalidArchive(problem(error)))
			Err(CaseClash({ directory, at })) => open_after_case_clash(directory, max_entries, at)
		}
	}

	## The stored name of the part `name` resolves to under OPC's ASCII
	## case-insensitive comparison.
	part_name : Archive, Str -> Try(Str, [MissingPart(Str)])
	part_name = |archive, name| {
		{ entry, .. } = lookup(archive, name)?
		Ok(entry.path)
	}

	## Inflate a part and verify its checksum. A part that declares more than
	## `max_bytes` fails before anything is allocated for it.
	extract : Archive, Str, U64 -> Try({ part : Str, content : List(U8) }, ExtractError)
	extract = |archive, name, max_bytes| {
		{ at, entry } = lookup(archive, name)?
		match archive.replaced.get(at) {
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
	chunks = |source| {
		advance = if source.replaced.is_empty() and source.removed.is_empty() {
			|cursor| cursor.next_keep()
		} else {
			|cursor| cursor.next(|at, _| change_entry(source, at))
		}
		Iter.custom(
			source.directory.directory().repack_cursor(Balanced),
			Ok(source.directory.directory().count() - source.removed.len() + 1),
			|cursor| match advance(cursor) {
				Ok(next) => Ok(next)
				Err(NoMore) => Err(NoMore)
				Err(_) => crash "roc-xlsx bug: Archive.open checked every entry, yet roc-zip refused to write one"
			},
		)
	}

	## The archive with a part's content replaced. Its name and its place in
	## the archive stay; it is compressed afresh when written.
	replace : Archive, Str, List(U8) -> Archive
	replace = |archive, name, content| {
		match archive.directory.position(name) {
			Ok(at) if !archive.removed.contains(at) => { ..archive, replaced: archive.replaced.insert(at, content) }
			_ => archive
		}
	}

	## The archive without a part.
	remove : Archive, Str -> Archive
	remove = |archive, name| {
		match archive.directory.position(name) {
			Ok(at) => { ..archive, removed: archive.removed.insert(at), replaced: archive.replaced.remove(at) }
			Err(_) => archive
		}
	}

	## The chunks of [Archive.chunks] as one byte list.
	to_bytes : Archive -> List(U8)
	to_bytes = |source| {
		repacked = if source.replaced.is_empty() and source.removed.is_empty() {
			source.directory.directory().repack_all(Balanced)
		} else {
			source.directory.directory().repack(
				|at, _| change_entry(source, at),
				Balanced,
			)
		}
		repacked ?? crash "roc-xlsx bug: Archive.open checked every entry, yet roc-zip refused to write one"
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

finish_observed : List(U8), U64, Zip.AsciiCaselessDirectory, Try({}, { at : U64, issue : CopyProblem }) -> Try(Archive, Archive.OpenError)
finish_observed = |bytes, max_entries, directory, validation| {
	records = directory.directory()
	if records.count() > max_entries {
		return Err(TooManyEntries)
	}
	match validation {
		Err({ at, issue }) => {
			entry = records.entry_at(at) ?? crash "roc-xlsx bug: ZIP observer reported an absent entry"
			Err(InvalidArchive(copy_problem(issue, entry.path)))
		}
		Ok({}) => finish_open(bytes, directory)
	}
}

# ZIP has already checked exact paths and the whole archive. Before the
# first case alias, only name and stored-size checks can fail. On its own
# record, the name check precedes the alias and the stored-size check follows.
open_after_case_clash : Zip.Directory, U64, U64 -> Try(Archive, Archive.OpenError)
open_after_case_clash = |directory, max_entries, alias_at| {
	entries = directory.entries()
	if entries.len() > max_entries {
		return Err(TooManyEntries)
	}
	var $at = 0.U64
	for entry in entries {
		check_part_name(entry.path)?
		if $at == alias_at {
			return Err(DuplicatePart(entry.path))
		}
		check_stored_size(entry)?
		$at = $at + 1
	}
	crash "roc-xlsx bug: ZIP reported an absent alias"
}

CopyProblem : [EmptyName, NameTooLong, StoredSizeMismatch]

copyability : U64, Zip.Method, U64, U64 -> Try({}, CopyProblem)
copyability = |name_length, method, compressed, uncompressed| {
	check_name_length(name_length)?
	if (stored_sizes_disagree(method, compressed, uncompressed)) Err(StoredSizeMismatch) else Ok({})
}

copy_problem : CopyProblem, Str -> Archive.Problem
copy_problem = |issue, path|
	match issue {
		EmptyName => EmptyEntryName
		NameTooLong => EntryNameTooLong(path)
		StoredSizeMismatch => SizeMismatch(path)
	}

check_name_length : U64 -> Try({}, CopyProblem)
check_name_length = |length| {
	if length == 0 {
		return Err(EmptyName)
	}
	if length > 65_535 {
		return Err(NameTooLong)
	}
	Ok({})
}

check_part_name : Str -> Try({}, [InvalidArchive(Archive.Problem)])
check_part_name = |path|
	check_name_length(path.count_utf8_bytes()).map_err(|issue| InvalidArchive(copy_problem(issue, path)))

# ZIP directory validation already checked the compressed payload range.
stored_sizes_disagree : Zip.Method, U64, U64 -> Bool
stored_sizes_disagree = |method, compressed, uncompressed|
	compressed != uncompressed and method == Stored

check_stored_size : Zip.Entry -> Try({}, [InvalidArchive(Archive.Problem)])
check_stored_size = |entry|
	if stored_sizes_disagree(entry.method, entry.compressed_size, entry.uncompressed_size) {
		Err(InvalidArchive(SizeMismatch(entry.path)))
	} else {
		Ok({})
	}

finish_open : List(U8), Zip.AsciiCaselessDirectory -> Try(Archive, Archive.OpenError)
finish_open = |bytes, directory| {
	if directory.position("[content_types].xml").is_err() {
		return Err(MissingPart("[Content_Types].xml"))
	}
	Ok(Archive.{ bytes, directory, replaced: Dict.empty(), removed: Set.empty() })
}

lookup : Archive, Str -> Try({ at : U64, entry : Zip.Entry }, [MissingPart(Str)])
lookup = |archive, name| {
	missing = MissingPart(name)
	at = archive.directory.position(name) ? |_| missing
	if archive.removed.contains(at) {
		return Err(missing)
	}
	entry = archive.directory.directory().entry_at(at) ? |_| missing
	Ok({ at, entry })
}

change_entry : Archive, U64 -> [Keep, Replace(List(U8)), Remove]
change_entry = |source, at|
	if source.removed.contains(at) {
		Remove
	} else {
		match source.replaced.get(at) {
			Ok(content) => Replace(content)
			Err(_) => Keep
		}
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

## Wider paths preserve their spelling and still replay an alias before
## reporting errors in the original ZIP and OPC order.
expect {
	suffix = "b".repeat(30)
	original = "A".concat(suffix)
	alias = "a".concat(suffix)
	parts = [
		{ path: "[Content_Types].xml", content: [] },
		{ path: original, content: [1] },
		{ path: alias, content: [2] },
		{ path: "b".concat(suffix), content: [3] },
	]
	bytes = Zip.create(parts, None)?
	archive = Archive.open(Zip.create(parts.take_first(2), None)?, 8)?
	last_central = bytes.len() - 22 - 46 - 31
	early_bad_size = bytes.set(last_central - 2 * (46 + 31) + 24, 2)?
	late_bad_range = bytes.set(last_central + 23, 64)?
	late_duplicate = bytes.set(last_central + 46, 'A')?
	archive.extract(alias, 8) == Ok({ part: original, content: [1] })
		and Archive.open(bytes, 8).map_ok(|_| {}) == Err(DuplicatePart(alias))
		and Archive.open(bytes, 3).map_ok(|_| {}) == Err(TooManyEntries)
		and Archive.open(early_bad_size, 8).map_ok(|_| {}) == Err(InvalidArchive(SizeMismatch(original)))
		and Archive.open(late_bad_range, 3).map_ok(|_| {}) == Err(InvalidArchive(Truncated))
		and Archive.open(late_duplicate, 3).map_ok(|_| {}) == Err(InvalidArchive(DuplicateEntry(original)))
}

## The raw packed index both resolves a caller's spelling and rejects a
## collision while reporting the later record's original name.
expect {
	parts = [
		{ path: "[Content_Types].xml", content: [] },
		{ path: "XL/media/data00000.bin", content: [1] },
		{ path: "xl/media/data00001.bin", content: [2] },
	]
	bytes = Zip.create(parts, None)?
	alias = Zip.create(parts.append({ path: "xl/Media/DATA00000.BIN", content: [3] }), None)?
	archive = Archive.open(bytes, 8)?
	archive.extract("xl/media/DATA00000.BIN", 8) == Ok({ part: "XL/media/data00000.bin", content: [1] })
		and archive.extract("XL/MEDIA/data00001.bin", 8) == Ok({ part: "xl/media/data00001.bin", content: [2] })
		and Archive.open(alias, 8).map_ok(|_| {}) == Err(DuplicatePart("xl/Media/DATA00000.BIN"))
}

## Replaying an alias preserves late ZIP errors and earlier OPC errors.
expect {
	parts = [
		{ path: "[Content_Types].xml", content: [] },
		{ path: "A.bin", content: [1] },
		{ path: "a.bin", content: [2] },
		{ path: "b.bin", content: [3] },
	]
	bytes = Zip.create(parts, None)?
	last_central = bytes.len() - 22 - 46 - 5
	early_bad_size = bytes.set(last_central - 2 * (46 + 5) + 24, 2)?
	late_bad_range = bytes.set(last_central + 23, 64)?
	late_duplicate = bytes.set(last_central + 46, 'A')?
	Archive.open(bytes, 8).map_ok(|_| {}) == Err(DuplicatePart("a.bin"))
		and Archive.open(bytes, 3).map_ok(|_| {}) == Err(TooManyEntries)
		and Archive.open(early_bad_size, 8).map_ok(|_| {}) == Err(InvalidArchive(SizeMismatch("A.bin")))
		and Archive.open(late_bad_range, 3).map_ok(|_| {}) == Err(InvalidArchive(Truncated))
		and Archive.open(late_duplicate, 3).map_ok(|_| {}) == Err(InvalidArchive(DuplicateEntry("A.bin")))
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

## Eight edits skip consecutive, leading and trailing entries.
expect {
	parts = [{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() }].concat(
		List.repeat({}, 9).map_with_index(|_, at| { path: "Part${(at + 1).to_str()}.bin", content: [at.to_u8_wrap()] }),
	)
	archive = Archive.open(Archive.create(parts), 20)?
	removed = ["[content_types].xml", "Part1.bin", "Part2.bin", "Part4.bin", "Part5.bin", "Part8.bin", "Part9.bin"]
	edited = removed.fold(archive, |state, path| state.remove(path)).replace("pArT3.BIN", [17])
	expected = [
		{ path: "Part3.bin", content: [17] },
		{ path: "Part6.bin", content: [5] },
		{ path: "Part7.bin", content: [6] },
	]
	iter = edited.chunks()
	chunks = List.from_iter(iter)
	whole = edited.to_bytes()
	iter.len_if_known() == Ok(4)
		and chunks.len() == 4
		and chunks.fold([], List.concat) == whole
		and whole == Archive.create(expected)
		and Zip.extract(whole)? == expected
}

## Larger edit sets keep identical bulk and streaming bytes.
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

## Copyability waits for ZIP validation and the entry limit, then reports
## the first issue ahead of any missing Content_Types part.
expect {
	parts = [{ path: "A.bin", content: [1] }, { path: "B.bin", content: [2] }]
	bytes = Zip.create(parts, None)?
	last_central = bytes.len() - 22 - 46 - 5
	first_central = last_central - 46 - 5
	bad_first_size = bytes.set(first_central + 24, 2)?
	bad_both_sizes = bad_first_size.set(last_central + 24, 2)?
	bad_final_range = bad_first_size.set(last_central + 23, 64)?
	# Treat the old first filename's bytes as extra data so the next
	# record remains at the same offset.
	blank_first = bad_both_sizes.set(first_central + 28, 0)?
	blank_first_with_extra = blank_first.set(first_central + 30, 5)?
	Archive.open(bytes, 8).map_ok(|_| {}) == Err(MissingPart("[Content_Types].xml"))
		and Archive.open(bad_both_sizes, 8).map_ok(|_| {}) == Err(InvalidArchive(SizeMismatch("A.bin")))
		and Archive.open(bad_both_sizes, 1).map_ok(|_| {}) == Err(TooManyEntries)
		and Archive.open(bad_final_range, 1).map_ok(|_| {}) == Err(InvalidArchive(Truncated))
		and Archive.open(blank_first_with_extra, 8).map_ok(|_| {}) == Err(InvalidArchive(EmptyEntryName))
}

## A large archive uses the sealed lookup during ordinary open and edits.
expect {
	count = 16_384
	prefix = [
		{ path: "[Content_Types].xml", content: [] },
		{ path: "XL/media/É0000000.bin", content: [3] },
		{ path: "extra/an intentionally long opaque part path.bin", content: [4] },
	]
	parts = prefix.concat(
		List.repeat({}, count - prefix.len()).map_with_index(
			|_, at| { path: "xl/media/data".concat(at.to_str()).concat(".bin"), content: [] },
		),
	)
	bytes = Zip.create(parts, None)?
	archive = Archive.open(bytes, count)?
	exact = Zip.read_directory(bytes)?
	edited = archive.replace("XL/MEDIA/DATA400.BIN", [7])
	reference = exact.repack(|at, _| if (at == 403) Replace([7]) else Keep, Balanced)?
	alias = Zip.create(parts.append({ path: "XL/MEDIA/DATA400.BIN", content: [5] }), None)?
	archive.extract("xl/media/É0000000.BIN", 8) == Ok({ part: "XL/media/É0000000.bin", content: [3] })
		and archive.extract("EXTRA/AN INTENTIONALLY LONG OPAQUE PART PATH.BIN", 8) == Ok({ part: "extra/an intentionally long opaque part path.bin", content: [4] })
		and archive.part_name("xl/media/é0000000.bin") == Err(MissingPart("xl/media/é0000000.bin"))
		and archive.part_name("XL/MEDIA/DATA400.BIN") == Ok("xl/media/data400.bin")
		and edited.to_bytes() == reference
		and Archive.open(bytes, count - 1).map_ok(|_| {}) == Err(TooManyEntries)
		and Archive.open(alias, count + 1).map_ok(|_| {}) == Err(DuplicatePart("XL/MEDIA/DATA400.BIN"))
}
