## Repackage an XLSX without interpreting or reserializing the workbook's parts.
import zip.Zip
import Xlsx

Archive :: { bytes : List(U8), entries : List(Zip.Entry) }.{
	OpenError : [ZipRead(Zip.ExtractError), MissingContentTypes]
	WriteError : [ZipRead(Zip.ExtractError), ZipWrite(Zip.CreateError)]

	## The state of an entry-at-a-time writer. It holds the input archive
	## and the output ZIP directory as it grows.
	Writer :: { source : Archive, at : U64, output : Zip.Writer }

	## Index an XLSX package. This checks the ZIP directory and the presence
	## of the OPC content types part. Use the reader to validate workbook data.
	## Opening only reads the directory.
	open : List(U8) -> Try(Archive, OpenError)
	open = |bytes| {
		index = Zip.entries(bytes) ? ZipRead
		if index.any(|entry| is_content_types(entry.path)) {
			Ok({ bytes, entries: index })
		} else {
			Err(MissingContentTypes)
		}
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
	next : Writer -> Try([Chunk({ writer : Writer, bytes : List(U8) }), Finished(List(U8))], WriteError)
	next = |state| {
		match state.source.entries.get(state.at) {
			Ok(entry) => {
				stored = Zip.compressed(state.source.bytes, entry) ? ZipRead
				added = Zip.add(state.output, Copied(stored)) ? ZipWrite
				Ok(
					Chunk({
						writer: { source: state.source, at: state.at + 1, output: added.writer },
						bytes: added.chunk,
					}),
				)
			}
			Err(_) => Ok(Finished(Zip.finish(state.output)))
		}
	}

	## Collect a repackaged workbook as one byte list. Use [Archive.next]
	## to write to a sink without allocating the entire output.
	repack : Archive -> Try(List(U8), WriteError)
	repack = |source| {
		var $state = Archive.writer(source)
		var $bytes = List.with_capacity(source.bytes.len())
		while Bool.True {
			match Archive.next($state)? {
				Chunk(chunk) => {
					$bytes = List.concat($bytes, chunk.bytes)
					$state = chunk.writer
				}
				Finished(directory) => return Ok(List.concat($bytes, directory))
			}
		}
	}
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
	rewritten = Archive.repack(archive)?
	Zip.extract(rewritten)? == Zip.extract(bytes)?
}

expect {
	original = Xlsx.create({ headers: ["Name", "Count"], rows: [["élan", "10"]] })
	source = Archive.open(original)?
	repacked = Archive.repack(source)?
	Zip.extract(original)? == Zip.extract(repacked)?
}

expect {
	archive = Zip.create([{ path: "text.txt", content: "not an XLSX".to_utf8() }], None)?
	Archive.open(archive).map_ok(|_| {}) == Err(MissingContentTypes)
}
