## The OPC package layer: a ZIP archive whose parts are found by name
## without regard to ASCII case, and copied into a new archive unchanged.
## This is the only module that sees roc-zip, so its types and errors stay
## out of the public API.
import zip.Zip

Archive :: {
	bytes : List(U8),
	copies : List(Zip.Compressed),
	entries : List(Zip.Entry),
	index : Dict(Str, U64),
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
		var $copies = List.with_capacity(entries.len())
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
			if $index.contains(key) {
				return Err(DuplicatePart(entry.path))
			}
			$index = $index.insert(key, $copies.len())
			$copies = $copies.append(Zip.compressed(bytes, entry) ? |error| InvalidArchive(problem(error)))
		}
		if !$index.contains("[content_types].xml") {
			return Err(MissingPart("[Content_Types].xml"))
		}
		Ok({ bytes, copies: $copies, entries, index: $index })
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
	chunks = |source|
		Iter.custom(
			Writing({ at: 0, output: Zip.writer({}) }),
			Ok(source.copies.len() + 1),
			|state|
				match state {
					Writing({ at, output }) =>
						match source.copies.get(at) {
							Ok(stored) =>
								match Zip.add(output, Copied(stored)) {
									Ok(added) => Ok((added.chunk, Writing({ at: at + 1, output: added.writer })))
									Err(_) => crash "roc-xlsx bug: Archive.open checked every entry, yet roc-zip refused to copy one"
								}
							Err(_) => Ok((Zip.finish(output), Written))
						}
					Written => Err(NoMore)
				},
		)

	## The chunks of [Archive.chunks] as one byte list.
	to_bytes : Archive -> List(U8)
	to_bytes = |source| Iter.fold(Archive.chunks(source), List.with_capacity(source.bytes.len()), List.concat)

	## A new archive of the given parts, each deflated. The writer passes
	## only constant, distinct, non-empty names.
	create : List({ path : Str, content : List(U8) }) -> List(U8)
	create = |parts|
		match Zip.create(parts, Balanced) {
			Ok(archive) => archive
			Err(_) => crash "roc-xlsx bug: the archive paths are constants, yet roc-zip refused one"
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

lookup : Archive, Str -> Try(Zip.Entry, [MissingPart(Str)])
lookup = |archive, name| {
	missing = MissingPart(name)
	at = archive.index.get(Archive.ascii_lowercase(name)) ? |_| missing
	archive.entries.get(at).map_err(|_| missing)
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

## Chunks are the entries in order, then the directory.
expect {
	parts = [{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() }, { path: "a.bin", content: [1, 2, 3] }]
	archive = Archive.open(Archive.create(parts), 8)?
	chunks = List.from_iter(Archive.chunks(archive))
	chunks.len() == 3 and Zip.extract(chunks.fold([], List.concat))? == parts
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

## A part over its size limit is refused before it is inflated.
expect {
	archive = Archive.open(Archive.create([{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() }]), 8)?
	archive.extract("[content_types].xml", 7) == Err(TooLarge({ part: "[Content_Types].xml" }))
		and archive.extract("[content_types].xml", 8).map_ok(|found| found.part) == Ok("[Content_Types].xml")
}
