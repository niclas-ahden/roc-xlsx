## Repackage an XLSX without interpreting or reserializing the workbook's parts.
import zip.Zip

Archive :: { bytes : List(U8), entries : List(Zip.Entry), copies : List(Zip.Compressed) }.{
	OpenError : [ZipRead(Zip.ExtractError), MissingContentTypes, EmptyEntryName, EntryNameTooLong(Str)]

	## The state of an entry-at-a-time writer. It holds the input archive
	## and the output ZIP directory as it grows.
	Writer :: { source : Archive, at : U64, output : Zip.Writer }

	## Index an XLSX package. This checks the ZIP directory, the presence of
	## the OPC content types part, and that every entry can be copied into a
	## new archive, so writing one cannot fail. Use the reader to validate
	## workbook data. Opening only reads the directory and local headers.
	open : List(U8) -> Try(Archive, OpenError)
	open = |bytes| {
		index = Zip.entries(bytes) ? ZipRead
		if !index.any(|entry| is_content_types(entry.path)) {
			return Err(MissingContentTypes)
		}
		var $copies = List.with_capacity(index.len())
		for entry in index {
			# These are the only checks the ZIP writer makes on a copied entry.
			# The directory reader already rejects duplicate names.
			if entry.path.is_empty() {
				return Err(EmptyEntryName)
			}
			if entry.path.count_utf8_bytes() > 65_535 {
				return Err(EntryNameTooLong(entry.path))
			}
			$copies = $copies.append(Zip.compressed(bytes, entry) ? ZipRead)
		}
		Ok({ bytes, entries: index, copies: $copies })
	}

	## List the ZIP entries in central-directory order without inflating them.
	entries : Archive -> List(Zip.Entry)
	entries = |archive| archive.entries

	## Read an entry from [Archive.entries] and verify its checksum.
	## The declared uncompressed size is checked against `max_bytes` first.
	extract : Archive, Zip.Entry, U64 -> Try(List(U8), Zip.ExtractError)
	extract = |archive, entry, limit| Zip.extract_entry(archive.bytes, entry, { max_bytes: limit })

	## Start repackaging, preserving all part names and contents, including
	## the original compressed payloads. ZIP headers and the directory are
	## written afresh.
	writer : Archive -> Writer
	writer = |source| { source, at: 0, output: Zip.writer({}) }

	## Produce the next entry as one chunk. Write chunks in order, then
	## write the bytes carried by `Finished` to complete the archive.
	next : Writer -> [Chunk({ writer : Writer, bytes : List(U8) }), Finished(List(U8))]
	next = |state| {
		match state.source.copies.get(state.at) {
			Ok(stored) => {
				added = match Zip.add(state.output, Copied(stored)) {
					Ok(result) => result
					Err(_) => crash "roc-xlsx bug: Archive.open checked every entry, yet roc-zip refused to copy one"
				}
				Chunk({
					writer: { source: state.source, at: state.at + 1, output: added.writer },
					bytes: added.chunk,
				})
			}
			Err(_) => Finished(Zip.finish(state.output))
		}
	}

	## The repackaged archive as a sequence of chunks: one per entry, then the
	## central directory.
	chunks : Archive -> Iter(List(U8))
	chunks = |source|
		Iter.custom(
			Writing(Archive.writer(source)),
			Ok(source.copies.len() + 1),
			|state|
				match state {
					Writing(current) =>
						match Archive.next(current) {
							Chunk(chunk) => Ok((chunk.bytes, Writing(chunk.writer)))
							Finished(directory) => Ok((directory, Written))
						}
					Written => Err(NoMore)
				},
		)

	## Collect a repackaged workbook as one byte list. Use [Archive.chunks]
	## to write to a sink without allocating the entire output.
	to_bytes : Archive -> List(U8)
	to_bytes = |source| Iter.fold(Archive.chunks(source), List.with_capacity(source.bytes.len()), List.concat)
}

# OPC compares logical item name prefixes using ASCII case-insensitivity.
is_content_types : Str -> Bool
is_content_types = |path| {
	expected = "[content_types].xml".to_utf8()
	bytes = path.to_utf8()
	bytes.len() == expected.len() and bytes.map(|byte| if (byte >= 'A' and byte <= 'Z') byte + 32 else byte) == expected
}

expect {
	bytes = Zip.create([{ path: "[content_types].XML", content: "<Types/>".to_utf8() }], None)?
	archive = Archive.open(bytes)?
	Zip.extract(Archive.to_bytes(archive))? == Zip.extract(bytes)?
}

## Chunks are the entries in order, then the directory.
expect {
	parts = [{ path: "[Content_Types].xml", content: "<Types/>".to_utf8() }, { path: "a.bin", content: [1, 2, 3] }]
	bytes = Zip.create(parts, Fastest)?
	archive = Archive.open(bytes)?
	chunks = List.from_iter(Archive.chunks(archive))
	chunks.len() == 3 and Zip.extract(chunks.fold([], List.concat))? == parts
}

expect {
	archive = Zip.create([{ path: "text.txt", content: "not an XLSX".to_utf8() }], None)?
	Archive.open(archive).map_ok(|_| {}) == Err(MissingContentTypes)
}
