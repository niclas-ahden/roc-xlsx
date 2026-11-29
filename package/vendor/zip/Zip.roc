## Create and extract ZIP archives in Roc.
##
## Supports DEFLATE compression (see `Compression`) and ZIP64, so files
## and archives larger than 4 GB work.
##
## [Zip.create] and [Zip.extract] work on whole archives. For untrusted
## archives, or to copy entries from one archive to another unchanged, read
## the index with [Zip.entries], then take each entry with
## [Zip.extract_entry] (inflated, within a size limit) or [Zip.compressed]
## (as stored). [Zip.writer] writes an archive one entry at a time.
## [Zip.create_items] records a Unix mode and a modification time for each
## file and directory, so programs keep their execute bits when extracted,
## and writes symbolic links. [Zip.kind] says which of those an entry is.
import crc32.Crc32
import deflate.Deflate

local_file_header_sig : U32
local_file_header_sig = 0x04034b50

central_dir_header_sig : U32
central_dir_header_sig = 0x02014b50

end_of_central_dir_sig : U32
end_of_central_dir_sig = 0x06054b50

zip64_eocd_locator_sig : U32
zip64_eocd_locator_sig = 0x07064b50

zip64_eocd_sig : U32
zip64_eocd_sig = 0x06064b50

# Extra fields are (id, size, data) blocks; this id marks the ZIP64 field
# holding 64-bit values whose 32-bit header fields overflowed.
zip64_extra_field_id : U16
zip64_extra_field_id = 0x0001

version_needed : U16
version_needed = 20

version_needed_zip64 : U16
version_needed_zip64 = 45

compression_method_store : U16
compression_method_store = 0

compression_method_deflate : U16
compression_method_deflate = 8

# Bit 11 of the general purpose flag: the filename is UTF-8. Without it,
# readers interpret filenames as CP437.
gp_flag_utf8 : U16
gp_flag_utf8 = 0x0800

# 1980-01-01, the earliest valid MS-DOS date (day and month are 1-based, so
# an all-zero date field is invalid).
dos_date_1980_01_01 : U16
dos_date_1980_01_01 = 0x0021

# The high byte of "version made by" names the system whose file attributes
# the external attributes field holds: 0 is MS-DOS, 3 is Unix, 19 is OS X.
host_msdos : U16
host_msdos = 0

host_unix : U16
host_unix = 3

host_osx : U16
host_osx = 19

# Unix file type bits, from <sys/stat.h>, and the permission bits beside them.
s_ifreg : U16
s_ifreg = 0o100000

s_ifdir : U16
s_ifdir = 0o040000

s_iflnk : U16
s_iflnk = 0o120000

# S_IFMT, the mask of the file type bits.
s_ifmt : U16
s_ifmt = 0o170000

permission_bits : U16
permission_bits = 0o7777

# The MS-DOS directory attribute, in the low byte of the external attributes.
msdos_directory : U32
msdos_directory = 0x10

# Fixed record sizes, before any variable-length name, extra field or comment.
local_header_len : U64
local_header_len = 30

central_header_len : U64
central_header_len = 46

end_of_central_dir_len : U64
end_of_central_dir_len = 22

# The ZIP64 end of central directory record and its locator.
zip64_end_len : U64
zip64_end_len = 56 + 20

# The end of central directory record ends with a comment of up to 65535
# bytes, so it starts no further than this from the end of the archive.
max_end_of_central_dir_distance : U64
max_end_of_central_dir_distance = end_of_central_dir_len + 65535

# DEFLATE expands at most 1032:1: a 258-byte match costs at least two bits,
# one for its length code and one for its distance code. A deflated entry
# that declares more than this per stored byte cannot be telling the truth.
max_inflate_ratio : U64
max_inflate_ratio = 1032

# The central directory so far: the records, how many there are, and the
# archive offset where the next local header goes.
WriteDirectory : { offset : U64, central : List(U8), count : U64 }

Zip := [].{

	## A file entry in the archive.
	##
	## The `path` can include directories (e.g. `"foo/bar.txt"`).
	ZipEntry : { path : Str, content : List(U8) }

	## How (and whether) [Zip.create] compresses entries.
	##
	## `None` stores entries uncompressed. The rest compress with DEFLATE,
	## trading speed for size, with the levels of
	## [roc-deflate](https://github.com/niclas-ahden/roc-deflate), a port of libdeflate:
	## `Fastest` is level 1, the quickest, `Balanced` is level 6, zlib's default
	## effort, and `Smallest` is level 12, the smallest archive libdeflate makes.
	##
	## With anything but `None`, an entry whose compressed form would not be
	## smaller (e.g. data that is already compressed) is stored uncompressed
	## instead, as ZIP tools conventionally do.
	Compression : [None, Fastest, Balanced, Smallest]

	## Errors that can occur when creating a ZIP archive.
	##
	## Paths are compared byte for byte, so `DuplicatePath` names a path that was
	## already written.
	CreateError : [
		EmptyPath(Str),
		PathTooLong(Str),
		DuplicatePath(Str),
	]

	## Errors that can occur when extracting a ZIP archive.
	##
	## `EntryTooLarge` is an entry that declares more bytes than the caller
	## allows, and `SizeMismatch` one whose content is not the size it declares.
	## `DuplicatePath` is a second entry with a path already in the archive, which
	## different readers resolve differently.
	ExtractError : [
		InvalidSignature,
		CompressionNotSupported(U16),
		CrcMismatch({ path : Str, expected : U32, actual : U32 }),
		InvalidFilename,
		TruncatedArchive,
		InvalidCompressedData(Str),
		EntryTooLarge({ path : Str, declared : U64, max_bytes : U64 }),
		SizeMismatch({ path : Str, declared : U64 }),
		DuplicatePath(Str),
	]

	## How an entry's data is stored: as-is, DEFLATE compressed, or with another
	## method, named by its ZIP method number, that this package cannot inflate
	## but can still copy (see [Zip.compressed]).
	Method : [Stored, Deflated, Other(U16)]

	## One central-directory record, with its data offset resolved from the local
	## header. The sizes are as declared by the archive, with every ZIP64 value
	## resolved. [Zip.extract_entry] checks the content against them.
	##
	## `mode` is the Unix mode when the record says it was made on Unix (or OS X),
	## and `modified` the time in its central header.
	Entry : {
		path : Str,
		method : Method,
		crc : U32,
		compressed_size : U64,
		uncompressed_size : U64,
		data_offset : U64,
		mode : UnixMode,
		modified : DosTime,
	}

	## Bounds for [Zip.extract_entry]. `Zip.extract_entry(bytes, entry, {})`
	## allows entries up to 1 GiB.
	EntryLimits := {
		## The most bytes an entry may declare. A larger entry fails with
		## `EntryTooLarge` before any memory is allocated for its content.
		max_bytes : U64 ?? 1_073_741_824,
	}

	## An entry's compressed bytes exactly as stored, with the facts needed to
	## write them again. [Zip.compressed] reads one, and [Zip.add] writes it with
	## `Copied`, so the CRC and sizes the writer copies always belong to these
	## bytes.
	Compressed :: { entry : Entry, bytes : List(U8) }

	## Options for [Zip.writer]. `Zip.writer({})` compresses with `Balanced`.
	WriterOptions := {
		compression : Compression ?? Balanced,
	}

	## An archive being written one entry at a time; see [Zip.writer]. It holds
	## the central directory written so far and the paths already used, never an
	## entry's content.
	Writer :: { compression : Compression, paths : Set(Str), dir : WriteDirectory, workspace : Deflate.ShortCompressor }

	## A ZIP directory read by [Zip.read_directory], bound to its source
	## bytes and containing unique paths in central-directory order.
	##
	## `directory.entries()` lists its [Zip.Entry] records. To write those
	## records with fresh headers, call `directory.repack(select, compression)`.
	## `select` receives the original zero-based index and entry, and returns
	## `Keep` to copy its stored data,
	## `Replace(content)` to write new bytes under the same path, or `Remove`
	## to omit it. Repacking returns the ZIP bytes or a `CannotCopy` or
	## `CannotWrite` error from the underlying archive operations.
	## Use `directory.repack_all(compression)` to keep every entry.
	## Use `directory.repack_cursor(compression)` to get the same bytes one
	## chunk at a time.
	Directory : IndexedDirectory

	## A validated directory with unique paths under ASCII case folding.
	AsciiCaselessDirectory : CaselessDirectory

	## The position of a streaming repack of a [Zip.Directory].
	##
	## Call `cursor.next(select)` with the same selector used for a bulk repack.
	## Call `cursor.next_keep()` to keep the next entry.
	## The result is the next retained entry's bytes and the advanced cursor,
	## or the final central directory chunk. The cursor reports `NoMore` after
	## that chunk, and reports `CannotCopy` or `CannotWrite` at the entry
	## where the underlying operation fails.
	RepackCursor : DirectoryCursor

	## A modification time as a ZIP header records it: the MS-DOS date and time
	## fields, in local time with no zone, to two seconds, from 1980 to 2107.
	## [Zip.dos_time] makes one from seconds since the Unix epoch.
	##
	## `date` is `(year - 1980) << 9 | month << 5 | day` and `time` is
	## `hour << 11 | minute << 5 | second / 2`. `{ date: 0x0021, time: 0 }` is
	## 1980-01-01 00:00:00, which is what entries record unless they are given a
	## time.
	DosTime : { date : U16, time : U16 }

	## An entry's Unix mode. The writer takes the permission bits, such as
	## `Unix(0o755)`, and adds the file type itself. The reader reports the whole
	## `st_mode`, type bits included, so a file written with `Unix(0o755)` reads
	## back as `Unix(0o100755)`.
	##
	## `NotRecorded` writes no Unix mode, as [Zip.create] does: the entry is
	## marked as made on MS-DOS, and readers fall back to their own default
	## permissions. Reading, it means the archive did not record one.
	UnixMode : [Unix(U16), NotRecorded]

	## A file with its metadata, for [Zip.create_items] and [Zip.add]. Only
	## `path` and `content` are required:
	##
	## ```roc
	## Zip.add(writer, File({ path: "MyApp.app/Contents/MacOS/MyApp", content: program, mode: Unix(0o755) }))
	## ```
	##
	## A record literal gets the defaults where Roc knows it is a `FileEntry`, so
	## one built in a lambda needs an annotation, such as a helper returning
	## [Zip.Item].
	FileEntry := {
		path : Str,
		content : List(U8),

		## The permission bits. With `Unix(bits)` the entry is marked as made on
		## Unix, and its external attributes hold `S_IFREG | bits` in their high
		## 16 bits, which unzip, bsdtar, ditto and Archive Utility restore.
		mode : UnixMode ?? NotRecorded,

		## Recorded in both the local and the central header.
		modified : DosTime ?? { date: 0x0021, time: 0 },
	}

	## A directory, for [Zip.create_items] and [Zip.add]. It is written as an
	## empty stored entry named `path` with a `/` appended if it does not end in
	## one, and with the MS-DOS directory attribute set.
	DirectoryEntry := {
		path : Str,

		## The permission bits. With `Unix(bits)` the external attributes also
		## hold `S_IFDIR | bits` in their high 16 bits.
		mode : UnixMode ?? NotRecorded,
		modified : DosTime ?? { date: 0x0021, time: 0 },
	}

	## A symbolic link, for [Zip.create_items] and [Zip.add]. It is written as
	## `zip -y` writes one: an entry made on Unix whose content is `target`
	## and whose external attributes hold `S_IFLNK | 0777`, which unzip,
	## bsdtar and ditto restore as a link.
	##
	## ```roc
	## Zip.add(writer, SymbolicLink({ path: "lib/current", target: "v2" }))
	## ```
	##
	## Nothing checks `target`. A `path` ending in `/` is extracted as a
	## directory, so give a link's path without one.
	SymbolicLinkEntry := {
		path : Str,
		target : Str,
		modified : DosTime ?? { date: 0x0021, time: 0 },
	}

	## One entry for [Zip.create_items]: a file, a directory or a symbolic
	## link, with metadata.
	Item : [File(FileEntry), Directory(DirectoryEntry), SymbolicLink(SymbolicLinkEntry)]

	## What an entry is, from [Zip.kind].
	EntryKind : [File, Directory, SymbolicLink, Other]

	## Create a ZIP archive from a list of entries. Returns the archive as bytes.
	##
	## The `Compression` argument decides whether entries are stored as-is
	## (`None`) or DEFLATE compressed (`Fastest` / `Balanced` / `Smallest`).
	##
	## ```roc
	## match Zip.create([
	## 	{ path: "hello.txt", content: "Hello!".to_utf8() },
	## 	{ path: "data/info.json", content: "{}".to_utf8() },
	## ], Balanced) {
	## 	Ok(archive) => # Use the archive bytes
	## 	Err(EmptyPath(path)) => # Path was empty
	## 	Err(PathTooLong(path)) => # Path exceeds 65535 bytes
	## 	Err(DuplicatePath(path)) => # Two entries share a path
	## }
	## ```
	##
	## The output depends only on the entries, their order and the
	## compression: timestamps are zeroed, and there are no data descriptors.
	## No Unix mode is recorded; [Zip.create_items] records one.
	create : List(ZipEntry), Compression -> Try(List(U8), CreateError)
	create = |files, compression| create_pending(files.map(content_pending), compression)

	## Create a ZIP archive from files, directories and symbolic links with
	## metadata: a Unix mode and a modification time per entry (see
	## [Zip.FileEntry], [Zip.DirectoryEntry] and [Zip.SymbolicLinkEntry]).
	##
	## ```roc
	## Zip.create_items([
	## 	Directory({ path: "MyApp.app/", mode: Unix(0o755) }),
	## 	Directory({ path: "MyApp.app/Contents/", mode: Unix(0o755) }),
	## 	File({ path: "MyApp.app/Contents/Info.plist", content: plist, mode: Unix(0o644) }),
	## ], Balanced)
	## ```
	##
	## Entries are written in the order given, and the output depends only on
	## them and the compression, as with [Zip.create]. An item with neither a
	## mode nor a time is written exactly as [Zip.create] writes the same file.
	create_items : List(Zip.Item), Compression -> Try(List(U8), CreateError)
	create_items = |items, compression| create_pending(items.map(item_pending), compression)

	## Extract entries from a ZIP archive.
	##
	## ```roc
	## match Zip.extract(zip_bytes) {
	## 	Ok(entries) => # List of { path, content }
	## 	Err(InvalidSignature) => # Not a valid ZIP file
	## 	Err(CompressionNotSupported(method)) => # Only store and deflate supported
	## 	Err(CrcMismatch({ path, expected, actual })) => # Data corruption
	## 	Err(InvalidFilename) => # Filename is not valid UTF-8
	## 	Err(TruncatedArchive) => # Archive is incomplete
	## 	Err(InvalidCompressedData(path)) => # Entry's DEFLATE stream is corrupt
	## 	Err(SizeMismatch({ path, declared })) => # Content is not its declared size
	## 	Err(DuplicatePath(path)) => # Two entries share a path
	## 	Err(EntryTooLarge(_)) => # Not returned by extract, which allows every declared size
	## }
	## ```
	##
	## Every entry is inflated, up to the size it declares, so a small
	## archive can still declare a large one. For an archive from an untrusted
	## source, list it with [Zip.entries] and extract what you need with
	## [Zip.extract_entry] and a limit.
	##
	## Security note: entry paths are returned exactly as stored in the
	## archive. A malicious archive can contain paths like `"../evil"` or
	## absolute paths, so check paths with [Zip.is_safe_path] (or your own
	## validation) before writing entries to disk (known as a "zip slip"
	## attack).
	extract : List(U8) -> Try(List(ZipEntry), ExtractError)
	extract = |bytes| {
		index = Zip.entries(bytes)?
		var $extracted = List.with_capacity(index.len())
		for entry in index {
			content = Zip.extract_entry(bytes, entry, { max_bytes: entry.uncompressed_size })?
			$extracted = $extracted.append({ path: entry.path, content })
		}
		Ok($extracted)
	}

	## The archive's entries, in central-directory order, without inflating
	## or checking any of them.
	##
	## This reads the central directory and the fixed part of each entry's
	## local header, so its work and memory grow with the central directory,
	## not with the sizes the entries declare. It checks that each entry's
	## data lies inside the archive and that no two entries share a path.
	##
	## ```roc
	## index = Zip.entries(zip_bytes)?
	## for entry in index {
	## 	if entry.uncompressed_size <= 1_048_576 {
	## 		content = Zip.extract_entry(zip_bytes, entry, { max_bytes: 1_048_576 })?
	## 		# ...
	## 	}
	## }
	## ```
	entries : List(U8) -> Try(List(Entry), ExtractError)
	entries = |bytes| {
		location = find_central_directory(bytes)?
		found = scan_records(
			bytes,
			location,
			no_entry_observer,
			|capacity| Ok(Set.with_capacity(capacity)),
			read_filename,
			|entry, _| entry,
			|paths, _, path, position, _| {
				inserted = paths.insert(path)
				if (inserted.len() == position) Err(IndexCollision({ at: position, path })) else Ok(inserted)
			},
		)
		match found {
			Ok({ records, .. }) => Ok(records)
			Err(CannotRead(error)) => Err(error)
			Err(IndexCollision({ path, .. })) => Err(DuplicatePath(path))
			Err(IndexUnavailable) => crash "roc-zip bug: exact path index unavailable"
		}
	}

	## Read [Zip.entries] and retain their source bytes in a [Zip.Directory].
	read_directory : List(U8) -> Try(Directory, ExtractError)
	read_directory = |bytes| {
		records = Zip.entries(bytes)?
		Ok(IndexedDirectory.{ bytes, storage: Records(records) })
	}

	## Read a directory with ASCII-case-insensitive lookup. The observer can
	## record a validation issue using the entry's filename byte count,
	## method and two declared sizes. Its first issue is returned separately
	## from ZIP validation.
	##
	## A case alias returns the first alias position and the fully validated
	## exact-path directory. A structural error or exact duplicate reported
	## by the exact-path reader takes priority over the alias.
	read_ascii_caseless_directory : List(U8), (U64, Method, U64, U64 -> Try({}, issue)) -> Try({ directory : AsciiCaselessDirectory, validation : EntryValidation(issue) }, [CannotRead(ExtractError), CaseClash({ directory : Directory, at : U64 })])
	read_ascii_caseless_directory = |bytes, observe| {
		match read_caseless_records(bytes, ObserveEntries(observe)) {
			Ok({ records, index, validation }) => {
				directory = IndexedDirectory.{ bytes, storage: Records(records) }
				Ok({ directory: CaselessDirectory.{ directory, index }, validation })
			}
			Err(CannotRead(error)) => Err(CannotRead(error))
			Err(IndexCollision({ at, .. })) => {
				directory = Zip.read_directory(bytes) ? CannotRead
				Err(CaseClash({ directory, at }))
			}
			Err(IndexUnavailable) => crash "roc-zip bug: keyed ASCII-caseless index unavailable"
		}
	}

	## Validate the same archive as [Zip.read_ascii_caseless_directory].
	## Where the ordinal index fits, keep the central offsets instead of
	## the entries. Accessing an entry reads that validated record again.
	read_ascii_caseless_offset_directory : List(U8), (U64, Method, U64, U64 -> Try({}, issue)) -> Try({ directory : AsciiCaselessDirectory, validation : EntryValidation(issue) }, [CannotRead(ExtractError), CaseClash({ directory : Directory, at : U64 })])
	read_ascii_caseless_offset_directory = |bytes, observe| {
		location = find_central_directory(bytes) ? CannotRead
		match scan_records(
			bytes,
			location,
			ObserveEntries(observe),
			new_ordinal_index,
			read_filename_length,
			|_, offset| offset,
			|slots, offsets, length, position, name_start| {
				hash = ordinal_hash_at(bytes, name_start, length)
				admit_ordinal_matching(
					slots,
					position,
					hash,
					bytes,
					offsets,
					{ start: name_start, length },
					|source, name| read_filename(source, name.start, name.length) ?? crash "roc-zip bug: invalid validated filename",
					|source, records, at, name| offset_raw_name_matches(source, records, at, name.start, name.length),
				)
			},
		) {
			Ok({ records, index, validation }) => {
				directory = IndexedDirectory.{ bytes, storage: Offsets(records) }
				Ok({ directory: CaselessDirectory.{ directory, index: Ordinals(index) }, validation })
			}
			Err(CannotRead(error)) => Err(CannotRead(error))
			Err(IndexCollision({ at, .. })) => {
				directory = Zip.read_directory(bytes) ? CannotRead
				Err(CaseClash({ directory, at }))
			}
			Err(IndexUnavailable) => match read_caseless_keyed_records(bytes, location, ObserveEntries(observe)) {
				Ok({ records, index, validation }) => {
					directory = IndexedDirectory.{ bytes, storage: Records(records) }
					Ok({ directory: CaselessDirectory.{ directory, index }, validation })
				}
				Err(CannotRead(error)) => Err(CannotRead(error))
				Err(IndexCollision({ at, .. })) => {
					directory = Zip.read_directory(bytes) ? CannotRead
					Err(CaseClash({ directory, at }))
				}
				Err(IndexUnavailable) => crash "roc-zip bug: keyed ASCII-caseless index unavailable"
			}
		}
	}

	## Inflate one entry from [Zip.entries], within `limits`.
	##
	## An entry that declares more than `max_bytes` fails with `EntryTooLarge`
	## before anything is allocated for it. Otherwise its output is reserved
	## at the declared size and inflation stops there, so content that runs
	## past or ends short of its declared size fails with `SizeMismatch`. The
	## CRC is checked last.
	##
	## A stored entry is returned as a slice of `bytes`, which keeps the whole
	## archive's allocation alive for as long as the slice is.
	##
	## ```roc
	## content = Zip.extract_entry(zip_bytes, entry, { max_bytes: 1_048_576 })?
	## ```
	extract_entry : List(U8), Entry, EntryLimits -> Try(List(U8), ExtractError)
	extract_entry = |bytes, entry, limits| {
		path = entry.path
		declared = entry.uncompressed_size
		if declared > limits.max_bytes {
			return Err(EntryTooLarge({ path, declared, max_bytes: limits.max_bytes }))
		}
		data = stored_bytes(bytes, entry)?
		content = match entry.method {
			Stored =>
				if entry.compressed_size != declared {
					return Err(SizeMismatch({ path, declared }))
				} else {
					data
				}
			Deflated => inflate(data, path, declared)?
			Other(method) => return Err(CompressionNotSupported(method))
		}
		actual = Crc32.checksum(content)
		if actual != entry.crc {
			Err(CrcMismatch({ path, expected: entry.crc, actual }))
		} else {
			Ok(content)
		}
	}

	## An entry's data exactly as the archive stores it, ready to be written
	## into another archive unchanged with [Zip.add]. Nothing is inflated,
	## copied or checked against the CRC: the bytes are a slice of `bytes`.
	## Call [Zip.extract_entry] as well when the content needs checking.
	##
	## Entries of any method can be copied, including ones this package
	## cannot inflate. A stored entry whose sizes disagree fails with
	## `SizeMismatch`, since writing it again would make an invalid archive.
	##
	## ```roc
	## copy = Zip.compressed(source_bytes, entry)?
	## { writer, chunk } = Zip.add(writer, Copied(copy))?
	## ```
	compressed : List(U8), Entry -> Try(Compressed, ExtractError)
	compressed = |bytes, entry| {
		check_copy_source(bytes.len(), entry)?
		Ok({ entry, bytes: bytes.sublist({ start: entry.data_offset, len: entry.compressed_size }) })
	}

	## Start an archive written one entry at a time. Each [Zip.add] returns
	## the next chunk of the archive, and [Zip.finish] the last one, so the
	## chunks can go to a file or a socket as they are made and the writer
	## holds only the central directory.
	##
	## ```roc
	## var $writer = Zip.writer({ compression: Fastest })
	## for entry in entries {
	## 	added = Zip.add($writer, Content(entry))?
	## 	File.append_bytes!(path, added.chunk)?
	## 	$writer = added.writer
	## }
	## File.append_bytes!(path, Zip.finish($writer))?
	## ```
	##
	## The chunks of `Content` entries followed by `finish` are the bytes
	## [Zip.create] returns for the same entries and compression.
	writer : WriterOptions -> Writer
	writer = |options| {
		compression: options.compression,
		paths: Set.empty(),
		dir: { offset: 0, central: [], count: 0 },
		workspace: Deflate.short_compressor(),
	}

	## Write one entry: its local header, name, extra field and data, as one
	## chunk. A `Content` or `File` entry is compressed whole with the
	## writer's compression, falling back to store, and its CRC and sizes are
	## known before its header is written, so the archive has no data
	## descriptors. A `Directory` is stored empty, and a `SymbolicLink`'s
	## content is its target. `File`, `Directory` and `SymbolicLink` carry a
	## Unix mode and a time, as in [Zip.create_items]. A `Copied`
	## entry keeps the method, CRC, sizes and bytes it was read with, but not
	## its mode or time, which are written as for `Content`, so a copied
	## symbolic link is a file holding its target.
	add : Writer, [Content(ZipEntry), Copied(Compressed), File(Zip.FileEntry), Directory(Zip.DirectoryEntry), SymbolicLink(Zip.SymbolicLinkEntry)] -> Try({ writer : Writer, chunk : List(U8) }, CreateError)
	add = |w, item| {
		written = match item {
			Content(entry) => write_pending(w, content_pending(entry))
			File(file) => write_pending(w, file_pending(file))
			Directory(directory) => write_pending(w, directory_pending(directory))
			SymbolicLink(link) => write_pending(w, link_pending(link))
			Copied(copy) => Zip.add_copied_into(w, copy, [])
		}?
		Ok({ writer: written.writer, chunk: written.bytes })
	}

	## Compress and append a new entry to the archive bytes already written
	## with this writer. Start with an empty list and append [Zip.finish]
	## once all entries are written.
	add_content_into : Writer, ZipEntry, List(U8) -> Try({ writer : Writer, bytes : List(U8) }, CreateError)
	add_content_into = |{ compression, paths: existing_paths, dir, workspace }, entry, bytes| {
		paths = check_path(existing_paths, entry.path)?
		written = append_content(dir, content_pending(entry), compression, bytes)
		Ok({ writer: { compression, paths, dir: written.dir, workspace }, bytes: written.out })
	}

	## Append a copied entry to the archive bytes already written with this
	## writer, starting with an empty list. As with [Zip.add], the method,
	## CRC, sizes and stored bytes are reused. Append [Zip.finish] once all
	## entries are written.
	add_copied_into : Writer, Compressed, List(U8) -> Try({ writer : Writer, bytes : List(U8) }, CreateError)
	add_copied_into = |{ compression, paths: existing_paths, dir, workspace }, copy, bytes| {
		paths = check_path(existing_paths, copy.entry.path)?
		written = append_copied(dir, copy.entry, copy.bytes, 0, bytes)
		Ok({ writer: { compression, paths, dir: written.dir, workspace }, bytes: written.out })
	}

	## The last chunk of the archive: the central directory, the ZIP64
	## records when they are needed, and the end of central directory record.
	finish : Writer -> List(U8)
	finish = |{ dir, .. }| {
		finish_into(dir, List.with_capacity(dir.central.len() + zip64_end_len + end_of_central_dir_len))
	}

	## The [Zip.DosTime] of `seconds` after the Unix epoch, in UTC, for an
	## entry's `modified` field (for example from `SOURCE_DATE_EPOCH`). A ZIP
	## header records two-second steps from 1980 to 2107, so an odd second
	## rounds down, and a time outside that range is its nearest end.
	##
	## ```roc
	## Zip.dos_time(0) # { date: 0x0021, time: 0 }, 1980-01-01 00:00:00
	## Zip.dos_time(1_700_000_000) # 2023-11-14 22:13:20
	## ```
	dos_time : U64 -> Zip.DosTime
	dos_time = |seconds| {
		# 1980-01-01 00:00:00 and 2107-12-31 23:59:58 UTC.
		at = seconds.max(315_532_800).min(4_354_819_198)
		{ year, month, day } = civil_from_days(at // 86_400)
		of_day = at % 86_400
		hour = of_day // 3600
		minute = (of_day % 3600) // 60
		second = of_day % 60
		{
			date: ((year - 1980).shl_wrap(9) + month.shl_wrap(5) + day).to_u16_wrap(),
			time: (hour.shl_wrap(11) + minute.shl_wrap(5) + second // 2).to_u16_wrap(),
		}
	}

	## Whether an entry path is safe to join onto an extraction directory.
	##
	## Returns `Bool.False` for absolute paths, paths with `..` components,
	## and paths containing `:` (Windows drive letters), which malicious
	## archives use to write outside the extraction directory (known as a
	## "zip slip" attack). Check paths from [Zip.extract] with this before
	## writing entries to disk.
	##
	## ```roc
	## Zip.is_safe_path("docs/readme.md") # Bool.True
	## Zip.is_safe_path("../secret") # Bool.False
	## Zip.is_safe_path("/etc/passwd") # Bool.False
	## ```
	is_safe_path : Str -> Bool
	is_safe_path = |path|
		if path.is_empty() or path.starts_with("/") or path.starts_with("\\") or path.contains(":") {
			Bool.False
		} else {
			# The ZIP spec mandates forward slashes, but be defensive about
			# backslashes since some Windows tools write them anyway.
			path.split_on("/").all(|part| part.split_on("\\").all(|component| component != ".."))
		}

	## What an entry from [Zip.entries] is: a regular `File`, a `Directory`, a
	## `SymbolicLink`, whose content from [Zip.extract_entry] is its target,
	## or `Other`. This is what unzip and bsdtar make of the entry when they
	## extract it, whichever system wrote the archive.
	##
	## When the entry records a Unix mode, its file type bits decide. When it
	## records none, as on Windows, or a mode without type bits, as some
	## writers do, the name decides: a directory's ends in `/`. A name ending
	## in `/` is a directory whenever its mode is a directory's or a regular
	## file's, since both readers make one.
	##
	## `Other` is a device, FIFO or socket, or an entry whose mode and name
	## disagree in a way readers resolve differently: unzip extracts a
	## directory mode on a name without `/` as a file, and bsdtar as a
	## directory. A program that writes only files and directories should
	## refuse `SymbolicLink` and `Other` entries.
	##
	## ```roc
	## for entry in Zip.entries(zip_bytes)? {
	## 	match Zip.kind(entry) {
	## 		File => # write Zip.extract_entry's bytes to entry.path
	## 		Directory => # create entry.path
	## 		SymbolicLink | Other => return Err(Unsupported(entry.path))
	## 	}
	## }
	## ```
	kind : Entry -> EntryKind
	kind = |entry| {
		directory_name = entry.path.ends_with("/")
		file_type = match entry.mode {
			Unix(mode) => mode.bitwise_and(s_ifmt)
			NotRecorded => 0
		}
		if file_type == 0 or file_type == s_ifreg {
			if directory_name {
				Directory
			} else {
				File
			}
		} else if file_type == s_ifdir {
			if directory_name {
				Directory
			} else {
				Other
			}
		} else if file_type == s_iflnk and !directory_name {
			SymbolicLink
		} else {
			Other
		}
	}
}

# --- Writing ---

## The roc-deflate level behind each DEFLATE setting of [Compression].
deflate_level : Zip.Compression -> [Store, Level(Deflate.Level)]
deflate_level = |compression|
	match compression {
		None => Store
		Fastest => Level(1)
		Balanced => Level(6)
		Smallest => Level(12)
	}

# An entry about to be written: its stored path, content, and the metadata
# its headers record.
Pending : { path : Str, content : List(U8), meta : Meta }

# The "version made by" host, the external file attributes, and the
# modification time.
Meta : { host : U16, external : U32, modified : Zip.DosTime }

# What Zip.create has always written: made on MS-DOS, no attributes, 1980.
content_meta : Meta
content_meta = { host: host_msdos, external: 0, modified: { date: dos_date_1980_01_01, time: 0 } }

content_pending : Zip.ZipEntry -> Pending
content_pending = |entry| { path: entry.path, content: entry.content, meta: content_meta }

item_pending : Zip.Item -> Pending
item_pending = |item|
	match item {
		File(file) => file_pending(file)
		Directory(directory) => directory_pending(directory)
		SymbolicLink(link) => link_pending(link)
	}

file_pending : Zip.FileEntry -> Pending
file_pending = |file| {
	path: file.path,
	content: file.content,
	meta: mode_meta(file.mode, s_ifreg, 0, file.modified),
}

# A directory's name ends in `/`. An empty path stays empty, so it fails as
# `EmptyPath` rather than naming the root.
directory_pending : Zip.DirectoryEntry -> Pending
directory_pending = |directory| {
	path: if directory.path.is_empty() or directory.path.ends_with("/") {
		directory.path
	} else {
		"${directory.path}/"
	},
	content: [],
	meta: mode_meta(directory.mode, s_ifdir, msdos_directory, directory.modified),
}

# A link is always made on Unix, since nothing else records one. Linux gives
# every link 0777, and readers ignore a link's permissions anyway.
link_pending : Zip.SymbolicLinkEntry -> Pending
link_pending = |link| {
	path: link.path,
	content: link.target.to_utf8(),
	meta: mode_meta(Unix(0o777), s_iflnk, 0, link.modified),
}

# With a Unix mode, the entry is made on Unix and the mode, with its file
# type, fills the high 16 bits of the external attributes. The low 16 bits
# keep the MS-DOS attributes either way.
mode_meta : Zip.UnixMode, U16, U32, Zip.DosTime -> Meta
mode_meta = |mode, file_type, dos_attributes, modified|
	match mode {
		Unix(bits) => {
			unix = file_type.bitwise_or(bits.bitwise_and(permission_bits))
			{ host: host_unix, external: unix.to_u32().shl_wrap(16).bitwise_or(dos_attributes), modified }
		}
		NotRecorded => { host: host_msdos, external: dos_attributes, modified }
	}

CaselessDirectory :: { directory : IndexedDirectory, index : CaselessIndex }.{

	## The validated original records and bytes used for writing again.
	directory : CaselessDirectory -> Zip.Directory
	directory = |source| source.directory

	## The original zero-based position of the matching path.
	position : CaselessDirectory, Str -> Try(U64, [KeyNotFound])
	position = |source, name| match source.directory.storage {
		Records(records) => caseless_position(source.index, records, name)
		Offsets(offsets) => match source.index {
			Ordinals(slots) => {
				hash = ordinal_hash_at(name.to_utf8(), 0, name.count_utf8_bytes())
				match ordinal_probe_matching(slots, hash, source.directory.bytes, offsets, name, offset_name_matches) {
					Found(at) => Ok(at)
					_ => Err(KeyNotFound)
				}
			}
			Keyed(_) => crash "roc-zip bug: offset-backed directory has a keyed index"
		}
	}
}

## A ZIP directory bound to the archive it came from, in original order
## with unique entry paths. Use [Zip.read_directory] to read one.
IndexedDirectory :: { bytes : List(U8), storage : [Records(List(Zip.Entry)), Offsets(List(U64))] }.{

	## The number of original entries, without reading them again.
	count : IndexedDirectory -> U64
	count = |source| match source.storage {
		Records(records) => records.len()
		Offsets(offsets) => offsets.len()
	}

	## An entry by its original zero-based position.
	entry_at : IndexedDirectory, U64 -> Try(Zip.Entry, [OutOfBounds])
	entry_at = |source, at| match source.storage {
		Records(records) => records.get(at)
		Offsets(offsets) => offsets.get(at).map_ok(|offset| entry_from_offset(source.bytes, offset))
	}

	## The entries, as listed by [Zip.entries].
	entries : IndexedDirectory -> List(Zip.Entry)
	entries = |source| match source.storage {
		Records(records) => records
		Offsets(offsets) => offsets.map(|offset| entry_from_offset(source.bytes, offset))
	}

	## Start writing a validated directory one chunk at a time.
	repack_cursor : IndexedDirectory, Zip.Compression -> DirectoryCursor
	repack_cursor = |source, compression| {
		source,
		compression,
		at: 0,
		dir: { offset: 0, central: [], count: 0 },
	}

	## Write each retained entry in its original order and with its original
	## path. `Keep` copies the stored data as [Zip.add] does for `Copied`;
	## `Replace` writes the new content, and `Remove` omits the entry.
	repack : IndexedDirectory, (U64, Zip.Entry -> [Keep, Replace(List(U8)), Remove]), Zip.Compression -> Try(List(U8), [CannotCopy(Zip.ExtractError), CannotWrite(Zip.CreateError)])
	repack = |source, select, compression| match source.storage {
		Records(records) => repack_records(source.bytes, records, |_, entry| entry, select, compression)
		Offsets(offsets) => repack_records(source.bytes, offsets, entry_from_offset, select, compression)
	}

	## Write every entry exactly as `repack(|_, _| Keep, compression)` would.
	repack_all : IndexedDirectory, Zip.Compression -> Try(List(U8), [CannotCopy(Zip.ExtractError), CannotWrite(Zip.CreateError)])
	repack_all = |source, compression| match source.storage {
		Records(records) => repack_records(source.bytes, records, |_, entry| entry, |_, _| Keep, compression)
		Offsets(offsets) => repack_offset_copies(source.bytes, offsets)
	}
}

# Offsets can be decoded as the writer consumes them. Both representations
# use the same reserve, selector, and writer operations in directory order.
repack_records : List(U8), List(record), (List(U8), record -> Zip.Entry), (U64, Zip.Entry -> [Keep, Replace(List(U8)), Remove]), Zip.Compression -> Try(List(U8), [CannotCopy(Zip.ExtractError), CannotWrite(Zip.CreateError)])
repack_records = |bytes, records, read_entry, select, compression| {
	var $dir = { offset: 0, central: [], count: 0 }
	var $out = List.with_capacity(bytes.len())
	entry_count = records.len()
	sample_at = entry_count // 4
	var $at = 0.U64
	for record in records {
		if $at == sample_at and $dir.count == sample_at and entry_count >= 1024 {
			$dir = reserve_repack_central($dir, sample_at, entry_count, bytes.len())
		}
		entry = read_entry(bytes, record)
		written = match select($at, entry) {
			Keep => {
				check_path_length(entry.path) ? CannotWrite
				check_copy_source(bytes.len(), entry) ? CannotCopy
				append_copied($dir, entry, bytes, entry.data_offset, $out)
			}
			Replace(content) => {
				check_path_length(entry.path) ? CannotWrite
				append_content($dir, content_pending({ path: entry.path, content }), compression, $out)
			}
			Remove => { dir: $dir, out: $out }
		}
		$dir = written.dir
		$out = written.out
		$at = $at + 1
	}
	Ok(finish_into($dir, $out))
}

# Estimate from the first dense quarter. Sparse selections use ordinary
# geometric growth and never reach this helper.
reserve_repack_central : WriteDirectory, U64, U64, U64 -> WriteDirectory
reserve_repack_central = |{ offset, central, count }, sample_at, entry_count, byte_count| {
	mean_size = (central.len() + sample_at - 1) // sample_at
	capacity = entry_count.times_saturated(mean_size).min(byte_count)
	reserved = if (capacity > central.capacity()) central.reserve(capacity - central.len()) else central
	{ offset, central: reserved, count }
}

repack_offset_copies : List(U8), List(U64) -> Try(List(U8), [CannotCopy(Zip.ExtractError), CannotWrite(Zip.CreateError)])
repack_offset_copies = |bytes, offsets| {
	var $dir = { offset: 0, central: [], count: 0 }
	var $out = List.with_capacity(bytes.len())
	entry_count = offsets.len()
	sample_at = entry_count // 4
	for offset in offsets {
		if $dir.count == sample_at and entry_count >= 1024 {
			$dir = reserve_repack_central($dir, sample_at, entry_count, bytes.len())
		}
		# The offset and bytes come from the same validated directory.
		# Copy the valid name directly from that immutable source.
		{ entry, .. } = read_central_with(bytes, offset, |source, start, length| Ok(source.sublist({ start, len: length }))) ?? crash "roc-zip bug: invalid validated entry offset"
		name = entry.path
		if name.is_empty() {
			return Err(CannotWrite(EmptyPath("")))
		}
		# The decoder confirms the compressed range, and ZIP's U16
		# name length fits the writer. Its stored-size check is separate.
		if entry.method == Stored and entry.compressed_size != entry.uncompressed_size {
			path = Str.from_utf8(name) ?? crash "roc-zip bug: invalid validated filename"
			return Err(CannotCopy(SizeMismatch({ path, declared: entry.uncompressed_size })))
		}
		written = append_copied_bytes($dir, entry, name, bytes, entry.data_offset, $out)
		$dir = written.dir
		$out = written.out
	}
	Ok(finish_into($dir, $out))
}

# Each cursor advances monotonically through one validated directory.
DirectoryCursor :: { source : IndexedDirectory, compression : Zip.Compression, at : U64, dir : WriteDirectory }.{

	## Write the next retained entry or the final central directory chunk.
	## The selector receives the original zero-based entry position.
	## `NoMore` indicates that the directory chunk has already been emitted.
	next : DirectoryCursor, (U64, Zip.Entry -> [Keep, Replace(List(U8)), Remove]) -> Try((List(U8), DirectoryCursor), [NoMore, CannotCopy(Zip.ExtractError), CannotWrite(Zip.CreateError)])
	next = |{ source, compression, at, dir }, select| {
		var $cursor = at
		limit = source.count()
		while $cursor < limit {
			entry = source.entry_at($cursor) ?? crash "ZIP cursor index is out of bounds"
			action = select($cursor, entry)
			$cursor = $cursor + 1
			match action {
				Remove => {}
				Keep => {
					check_path_length(entry.path) ? CannotWrite
					check_copy_source(source.bytes.len(), entry) ? CannotCopy
					added = append_copied(dir, entry, source.bytes, entry.data_offset, [])
					return Ok((added.out, { source, compression, at: $cursor, dir: added.dir }))
				}
				Replace(content) => {
					check_path_length(entry.path) ? CannotWrite
					added = append_content(dir, content_pending({ path: entry.path, content }), compression, [])
					return Ok((added.out, { source, compression, at: $cursor, dir: added.dir }))
				}
			}
		}
		if $cursor == limit {
			tail = finish_cursor_tail(dir)
			Ok((tail, { source, compression, at: limit + 1, dir: { offset: 0, central: [], count: 0 } }))
		} else {
			Err(NoMore)
		}
	}

	## The next chunk as emitted by `next(|_, _| Keep)`.
	next_keep : DirectoryCursor -> Try((List(U8), DirectoryCursor), [NoMore, CannotCopy(Zip.ExtractError), CannotWrite(Zip.CreateError)])
	next_keep = |cursor| match cursor.source.storage {
		Records(_) => cursor.next(|_, _| Keep)
		Offsets(offsets) => {
			{ source, compression, at, dir } = cursor
			limit = offsets.len()
			if at == limit {
				tail = finish_cursor_tail(dir)
				return Ok((tail, { source, compression, at: limit + 1, dir: { offset: 0, central: [], count: 0 } }))
			}
			if at > limit {
				return Err(NoMore)
			}

			offset = offsets.get(at) ?? crash "ZIP cursor index is out of bounds"
			bytes = source.bytes
			# Copy the original UTF-8 bytes from the validated source.
			{ entry, .. } = read_central_with(bytes, offset, |archive, start, length| Ok(archive.sublist({ start, len: length }))) ?? crash "roc-zip bug: invalid validated entry offset"
			name = entry.path
			if name.is_empty() {
				return Err(CannotWrite(EmptyPath("")))
			}
			if entry.method == Stored and entry.compressed_size != entry.uncompressed_size {
				path = Str.from_utf8(name) ?? crash "roc-zip bug: invalid validated filename"
				return Err(CannotCopy(SizeMismatch({ path, declared: entry.uncompressed_size })))
			}
			added = append_copied_bytes(dir, entry, name, bytes, entry.data_offset, [])
			Ok((added.out, { source, compression, at: at + 1, dir: added.dir }))
		}
	}
}

write_pending : Zip.Writer, Pending -> Try({ writer : Zip.Writer, bytes : List(U8) }, Zip.CreateError)
write_pending = |{ compression, paths: existing_paths, dir, workspace }, entry| {
	paths = check_path(existing_paths, entry.path)?
	length = entry.content.len()
	if compression == Balanced and length > 31 and length <= Deflate.short_input_limit {
		added = append_short(dir, entry, workspace)
		return Ok({ writer: { compression, paths, dir: added.dir, workspace: added.compressor }, bytes: added.out })
	}
	capacity = local_header_len + entry.path.count_utf8_bytes() + 20 + content_capacity(entry.content.len(), compression)
	written = append_content(dir, entry, compression, List.with_capacity(capacity))
	Ok({ writer: { compression, paths, dir: written.dir, workspace }, bytes: written.out })
}

# Short payload sizes always fit the local header's U32 size fields.
append_short : WriteDirectory, Pending, Deflate.ShortCompressor -> { dir : WriteDirectory, out : List(U8), compressor : Deflate.ShortCompressor }
append_short = |dir, entry, active| {
	content = entry.content
	len = content.len()
	name = entry.path.to_utf8()
	crc = Crc32.checksum(content)
	meta = entry.meta
	data_start = local_header_len + name.len()
	reserved = List.with_capacity(data_start + Deflate.compress_bound(len))
	with_header = append_local_header(reserved, { name, crc, method: compression_method_deflate, compressed_len: 0, uncompressed_len: len, meta })
	compressed = Deflate.compress_short_into(active, content, with_header) ?? crash "ZIP checked short input size"
	deflated_len = compressed.output.len() - data_start
	if deflated_len < len {
		header = { name, crc, method: compression_method_deflate, compressed_len: deflated_len, uncompressed_len: len, meta }
		patched = set_u32_le(compressed.output, 18, deflated_len.to_u32_wrap())
		{ dir: add_central_record(dir, header, patched.len()), out: patched, compressor: compressed.compressor }
	} else {
		header = { name, crc, method: compression_method_store, compressed_len: len, uncompressed_len: len, meta }
		stored = compressed.output.take_first(data_start).append_sublist(content, { start: 0, len })
		with_method = set_u16_le(stored, 8, compression_method_store)
		patched = set_u32_le(with_method, 18, len.to_u32_wrap())
		{ dir: add_central_record(dir, header, patched.len()), out: patched, compressor: compressed.compressor }
	}
}

create_pending : List(Pending), Zip.Compression -> Try(List(U8), Zip.CreateError)
create_pending = |pending, compression| {
	validate_entries(pending)?
	var $dir = { offset: 0, central: List.with_capacity(central_dir_capacity(pending)), count: 0 }
	var $out = List.with_capacity(initial_archive_capacity(pending, compression))
	for entry in pending {
		written = append_content($dir, entry, compression, $out)
		$dir = written.dir
		$out = written.out
	}
	Ok(finish_into($dir, $out))
}

# Check paths in order, as `add` would, so `create` fails before it
# compresses anything.
validate_entries : List(Pending) -> Try({}, Zip.CreateError)
validate_entries = |pending| {
	var $paths = Set.with_capacity(pending.len())
	for entry in pending {
		$paths = check_path($paths, entry.path)?
	}
	Ok({})
}

check_path : Set(Str), Str -> Try(Set(Str), Zip.CreateError)
check_path = |paths, path| {
	check_path_length(path)?
	previous_count = paths.len()
	updated = paths.insert(path)
	if (updated.len() == previous_count) Err(DuplicatePath(path)) else Ok(updated)
}

check_path_length : Str -> Try({}, Zip.CreateError)
check_path_length = |path|
	if path.is_empty() {
		Err(EmptyPath(path))
	} else if path.count_utf8_bytes() > 65535 {
		Err(PathTooLong(path))
	} else {
		Ok({})
	}

# Every central record, with the largest ZIP64 extra field each could need.
central_dir_capacity : List(Pending) -> U64
central_dir_capacity = |entries|
	entries.fold(0, |total, entry| total + central_header_len + entry.path.count_utf8_bytes() + 28)

# Stored, an archive's size is known up front, so it is allocated once. A
# compressed archive starts with room for its headers and grows
# geometrically as entries are compressed into it.
initial_archive_capacity : List(Pending), Zip.Compression -> U64
initial_archive_capacity = |entries, compression| {
	headers = entries.fold(0, |total, entry| total + local_header_len + entry.path.count_utf8_bytes() + 20)
	data = match compression {
		None => entries.fold(0, |total, entry| total + entry.content.len())
		_ => 0
	}
	headers + data + central_dir_capacity(entries) + zip64_end_len + end_of_central_dir_len
}

# The room an entry's data needs while it is written.
content_capacity : U64, Zip.Compression -> U64
content_capacity = |len, compression|
	match compression {
		None => len
		_ => Deflate.compress_bound(len)
	}

# Make room for `spare` more bytes, at least doubling when the list must
# grow. `List.reserve` grows to exactly what is asked, so reserving once per
# entry would copy the whole archive once per entry.
reserve_geometric : List(U8), U64 -> List(U8)
reserve_geometric = |list, spare|
	if list.capacity() - list.len() >= spare {
		list
	} else {
		list.reserve(spare.max(list.len()))
	}

append_content : WriteDirectory, Pending, Zip.Compression, List(U8) -> { dir : WriteDirectory, out : List(U8) }
append_content = |dir, entry, compression, out| {
	content = entry.content
	meta = entry.meta
	name = entry.path.to_utf8()
	crc = Crc32.checksum(content)
	len = content.len()
	start = out.len()
	# Empty content never deflates smaller, and storing it straight away
	# writes the bytes the fallback below would, without starting a
	# compressor.
	effort = if len == 0 {
		Store
	} else {
		deflate_level(compression)
	}
	match effort {
		Store => {
			header = { name, crc, method: compression_method_store, compressed_len: len, uncompressed_len: len, meta }
			data_start = local_header_len + name.len() + local_extra_len(len, len)
			with_header = append_local_header(reserve_geometric(out, data_start + len), header)
			appended = with_header.append_sublist(content, { start: 0, len })
			{ dir: add_central_record(dir, header, appended.len() - start), out: appended }
		}
		Level(level) => {
			# Compress straight into the output after a header that assumes
			# DEFLATE, then patch its method and compressed size. DEFLATE is
			# kept only when it is smaller, and stored data is exactly `len`
			# bytes, so whether the header needs ZIP64 sizes depends on `len`
			# alone and the header's length is known before compressing.
			zip64 = len >= 0xFFFFFFFF
			data_start = start + local_header_len + name.len() + local_extra_len(len, len)
			reserved = reserve_geometric(out, data_start - start + Deflate.compress_bound(len))
			with_header = append_local_header(reserved, { name, crc, method: compression_method_deflate, compressed_len: 0, uncompressed_len: len, meta })
			deflated = Deflate.compress_into(content, level, with_header)
			deflated_len = deflated.len() - data_start
			# The compressed size sits in the 32-bit field, or after the
			# uncompressed size in the ZIP64 extra field.
			size_at = if zip64 {
				start + local_header_len + name.len() + 12
			} else {
				start + 18
			}
			if deflated_len < len {
				header = { name, crc, method: compression_method_deflate, compressed_len: deflated_len, uncompressed_len: len, meta }
				patched = if zip64 {
					set_u64_le(deflated, size_at, deflated_len)
				} else {
					set_u32_le(deflated, size_at, deflated_len.to_u32_wrap())
				}
				{ dir: add_central_record(dir, header, patched.len() - start), out: patched }
			} else {
				header = { name, crc, method: compression_method_store, compressed_len: len, uncompressed_len: len, meta }
				stored = deflated.take_first(data_start).append_sublist(content, { start: 0, len })
				with_method = set_u16_le(stored, start + 8, compression_method_store)
				patched = if zip64 {
					set_u64_le(with_method, size_at, len)
				} else {
					set_u32_le(with_method, size_at, len.to_u32_wrap())
				}
				{ dir: add_central_record(dir, header, patched.len() - start), out: patched }
			}
		}
	}
}

# Append a range whose compressed size and bounds have already been checked.
append_copied : WriteDirectory, Zip.Entry, List(U8), U64, List(U8) -> { dir : WriteDirectory, out : List(U8) }
append_copied = |dir, entry, source_bytes, data_start, out|
	append_copied_bytes(dir, entry, entry.path.to_utf8(), source_bytes, data_start, out)

append_copied_bytes : WriteDirectory, CentralEntry(path), List(U8), List(U8), U64, List(U8) -> { dir : WriteDirectory, out : List(U8) }
append_copied_bytes = |dir, entry, name, source_bytes, data_start, out| {
	header = {
		name,
		crc: entry.crc,
		method: method_code(entry.method),
		compressed_len: entry.compressed_size,
		uncompressed_len: entry.uncompressed_size,
		meta: content_meta,
	}
	data_len = entry.compressed_size
	record_len = local_header_len + name.len() + local_extra_len(header.uncompressed_len, header.compressed_len) + data_len
	start = out.len()
	written = append_local_header(reserve_geometric(out, record_len), header).append_sublist(source_bytes, { start: data_start, len: data_len })
	{ dir: add_central_record(dir, header, written.len() - start), out: written }
}

method_code : Zip.Method -> U16
method_code = |method|
	match method {
		Stored => compression_method_store
		Deflated => compression_method_deflate
		Other(code) => code
	}

method_from_code : U16 -> Zip.Method
method_from_code = |code|
	if code == compression_method_store {
		Stored
	} else if code == compression_method_deflate {
		Deflated
	} else {
		Other(code)
	}

# What a local and a central header both record about an entry.
Header : { name : List(U8), crc : U32, method : U16, compressed_len : U64, uncompressed_len : U64, meta : Meta }

# In the local header, if either size overflows, both 32-bit size fields get
# the sentinel and the ZIP64 extra field must hold both sizes.
local_extra_len : U64, U64 -> U64
local_extra_len = |uncompressed_len, compressed_len|
	if uncompressed_len >= 0xFFFFFFFF or compressed_len >= 0xFFFFFFFF {
		20
	} else {
		0
	}

append_local_header : List(U8), Header -> List(U8)
append_local_header = |out, header| {
	u = header.uncompressed_len
	c = header.compressed_len
	extra_len = local_extra_len(u, c)
	zip64 = extra_len > 0
	with_fixed = out
		|> put_u32(local_file_header_sig)
		|> put_u16(
			if zip64 {
				version_needed_zip64
			} else {
				version_needed
			},
		)
		|> put_u16(gp_flag_utf8) # General purpose bit flag
		|> put_u16(header.method)
		|> put_u16(header.meta.modified.time) # Last mod time
		|> put_u16(header.meta.modified.date) # Last mod date
		|> put_u32(header.crc)
	# Compressed then uncompressed size; with ZIP64 both real values live
	# in the extra field
		|> put_u32(
			if zip64 {
				0xFFFFFFFF
			} else {
				c.to_u32_wrap()
			},
		)
		|> put_u32(
			if zip64 {
				0xFFFFFFFF
			} else {
				u.to_u32_wrap()
			},
		)
		|> put_u16(header.name.len().to_u16_wrap())
		|> put_u16(extra_len.to_u16_wrap())
		.append_sublist(header.name, { start: 0, len: header.name.len() })
	if zip64 {
		with_fixed
			|> put_u16(zip64_extra_field_id)
			|> put_u16(16) # Data size
			|> put_u64(u)
			|> put_u64(c)
	} else {
		with_fixed
	}
}

# Record an entry whose local record, `record_len` bytes, starts at the
# directory's current offset.
add_central_record : WriteDirectory, Header, U64 -> WriteDirectory
add_central_record = |{ offset, count, central: existing_central }, header, record_len| {
	u = header.uncompressed_len
	c = header.compressed_len
	# A ZIP64 extra field holds only the values whose 32-bit fields
	# overflowed, in order: uncompressed size, compressed size, local header
	# offset.
	overflowing = if u < 0xFFFFFFFF and c < 0xFFFFFFFF and offset < 0xFFFFFFFF {
		[]
	} else {
		[u, c, offset].keep_if(|value| value >= 0xFFFFFFFF)
	}
	extra_len = if overflowing.is_empty() {
		0
	} else {
		4 + 8 * overflowing.len()
	}
	version = if overflowing.is_empty() {
		version_needed
	} else {
		version_needed_zip64
	}
	with_fixed = reserve_geometric(existing_central, central_header_len + header.name.len() + extra_len)
		|> put_u32(central_dir_header_sig)
		|> put_u16(header.meta.host.shl_wrap(8).bitwise_or(version)) # Version made by
		|> put_u16(version) # Version needed to extract
		|> put_u16(gp_flag_utf8) # General purpose bit flag
		|> put_u16(header.method)
		|> put_u16(header.meta.modified.time) # Last mod time
		|> put_u16(header.meta.modified.date) # Last mod date
		|> put_u32(header.crc)
		|> put_zip64_u32(c) # Compressed size
		|> put_zip64_u32(u) # Uncompressed size
		|> put_u16(header.name.len().to_u16_wrap())
		|> put_u16(extra_len.to_u16_wrap())
		|> put_u16(0) # File comment length
		|> put_u16(0) # Disk number start
		|> put_u16(0) # Internal file attributes
		|> put_u32(header.meta.external) # External file attributes
		|> put_zip64_u32(offset) # Relative offset of local header
		.append_sublist(header.name, { start: 0, len: header.name.len() })
	central =
		if overflowing.is_empty() {
			with_fixed
		} else {
			with_extra = with_fixed |> put_u16(zip64_extra_field_id) |> put_u16((8 * overflowing.len()).to_u16_wrap())
			overflowing.fold(with_extra, |bytes, value| bytes |> put_u64(value))
		}
	{ offset: offset + record_len, central, count: count + 1 }
}

finish_into : WriteDirectory, List(U8) -> List(U8)
finish_into = |dir, out| {
	central_dir_offset = dir.offset
	central_dir_size = dir.central.len()
	entry_count = dir.count
	needs_zip64 =
		entry_count >= 0xFFFF or central_dir_size >= 0xFFFFFFFF or central_dir_offset >= 0xFFFFFFFF
	# Exact, not geometric: this is the archive's last growth.
	tail_len = central_dir_size + (
		if needs_zip64 {
			zip64_end_len
		} else {
			0
		}
	) + end_of_central_dir_len
	room = if out.capacity() - out.len() >= tail_len {
		out
	} else {
		out.reserve(tail_len)
	}
	room.append_sublist(dir.central, { start: 0, len: central_dir_size }) |> append_end_records(entry_count, central_dir_size, central_dir_offset)
}

# The cursor emits the directory as a separate chunk, so extend its byte list
# directly. Retained cursor snapshots continue to share the original bytes.
finish_cursor_tail : WriteDirectory -> List(U8)
finish_cursor_tail = |{ offset, central, count }| {
	size = central.len()
	footer = end_records_size(count, size, offset)
	room = if central.capacity() - size >= footer {
		central
	} else {
		central.reserve(footer)
	}
	append_end_records(room, count, size, offset)
}

needs_zip64_end : U64, U64, U64 -> Bool
needs_zip64_end = |entry_count, central_dir_size, central_dir_offset|
	entry_count >= 0xFFFF or central_dir_size >= 0xFFFFFFFF or central_dir_offset >= 0xFFFFFFFF

end_records_size : U64, U64, U64 -> U64
end_records_size = |entry_count, central_dir_size, central_dir_offset|
	if needs_zip64_end(entry_count, central_dir_size, central_dir_offset) {
		zip64_end_len + end_of_central_dir_len
	} else {
		end_of_central_dir_len
	}

# The end of central directory record, preceded by the ZIP64 end of central
# directory record and locator past any of the classic limits.
append_end_records : List(U8), U64, U64, U64 -> List(U8)
append_end_records = |out, entry_count, central_dir_size, central_dir_offset| {
	needs_zip64 =
		entry_count >= 0xFFFF or central_dir_size >= 0xFFFFFFFF or central_dir_offset >= 0xFFFFFFFF
	with_zip64 =
		if needs_zip64 {
			out
				|> put_u32(zip64_eocd_sig)
				|> put_u64(44) # Size of the record after this field
				|> put_u16(version_needed_zip64) # Version made by
				|> put_u16(version_needed_zip64) # Version needed to extract
				|> put_u32(0) # Number of this disk
				|> put_u32(0) # Disk where central directory starts
				|> put_u64(entry_count) # Entries on this disk
				|> put_u64(entry_count) # Total entries
				|> put_u64(central_dir_size) # Size of central directory
				|> put_u64(central_dir_offset) # Offset of central directory
			# The locator
				|> put_u32(zip64_eocd_locator_sig)
				|> put_u32(0) # Disk with the ZIP64 end of central directory
				|> put_u64(central_dir_offset + central_dir_size) # Its offset
				|> put_u32(1) # Total number of disks
		} else {
			out
		}
	with_zip64
		|> put_u32(end_of_central_dir_sig)
		|> put_u16(0) # Number of this disk
		|> put_u16(0) # Disk where central directory starts
		|> put_zip64_u16(entry_count) # Entries on this disk
		|> put_zip64_u16(entry_count) # Total entries
		|> put_zip64_u32(central_dir_size) # Size of central directory
		|> put_zip64_u32(central_dir_offset) # Offset of central directory
		|> put_u16(0) # Comment length
}

# --- Encoding ---

put_u16 : List(U8), U16 -> List(U8)
put_u16 = |bytes, n| n.to_u64().append_le_bytes_to(bytes, 2) ?? crash "ZIP U16 width is out of bounds"

put_u32 : List(U8), U32 -> List(U8)
put_u32 = |bytes, n| n.to_u64().append_le_bytes_to(bytes, 4) ?? crash "ZIP U32 width is out of bounds"

put_u64 : List(U8), U64 -> List(U8)
put_u64 = |bytes, n| n.append_le_bytes_to(bytes, 8) ?? crash "ZIP U64 width is out of bounds"

# 32-bit header fields hold 0xFFFFFFFF (and the 16-bit entry count 0xFFFF)
# when the real value doesn't fit; readers then look for the real value in a
# ZIP64 extra field or the ZIP64 end of central directory record.
put_zip64_u32 : List(U8), U64 -> List(U8)
put_zip64_u32 = |bytes, value|
	bytes
		|> put_u32(
			if value >= 0xFFFFFFFF {
				0xFFFFFFFF
			} else {
				value.to_u32_wrap()
			},
		)

put_zip64_u16 : List(U8), U64 -> List(U8)
put_zip64_u16 = |bytes, value|
	bytes
		|> put_u16(
			if value >= 0xFFFF {
				0xFFFF
			} else {
				value.to_u16_wrap()
			},
		)

# Overwrite little-endian fields of bytes already written. Every caller
# passes a position inside the header it just wrote.
set_u8 : List(U8), U64, U8 -> List(U8)
set_u8 = |bytes, at, n|
	match bytes.set(at, n) {
		Ok(set) => set
		Err(OutOfBounds) => crash "set_u8: a header field lies outside the header just written"
	}

set_u16_le : List(U8), U64, U16 -> List(U8)
set_u16_le = |bytes, at, n|
	set_u8(set_u8(bytes, at, n.to_u8_wrap()), at + 1, n.shr_zf_wrap(8).to_u8_wrap())

set_u32_le : List(U8), U64, U32 -> List(U8)
set_u32_le = |bytes, at, n|
	set_u16_le(set_u16_le(bytes, at, n.to_u16_wrap()), at + 2, n.shr_zf_wrap(16).to_u16_wrap())

set_u64_le : List(U8), U64, U64 -> List(U8)
set_u64_le = |bytes, at, n|
	set_u32_le(set_u32_le(bytes, at, n.to_u32_wrap()), at + 4, n.shr_zf_wrap(32).to_u32_wrap())

encode_u16_le : U16 -> List(U8)
encode_u16_le = |n| [] |> put_u16(n)

encode_u32_le : U32 -> List(U8)
encode_u32_le = |n| [] |> put_u32(n)

encode_u64_le : U64 -> List(U8)
encode_u64_le = |n| [] |> put_u64(n)

expect encode_u16_le(0x1234) == [0x34, 0x12]
expect encode_u32_le(0x12345678) == [0x78, 0x56, 0x34, 0x12]
expect encode_u64_le(0x123456789ABCDEF0) == [0xF0, 0xDE, 0xBC, 0x9A, 0x78, 0x56, 0x34, 0x12]
expect set_u32_le([0, 0, 0, 0, 0, 0], 1, 0x12345678) == [0, 0x78, 0x56, 0x34, 0x12, 0]

# --- Reading ---

# The scalar loads check their entire width before dereferencing an offset.
decode_u16_le : List(U8), U64 -> Try(U16, [OutOfBounds])
decode_u16_le = U16.from_le_bytes

decode_u32_le : List(U8), U64 -> Try(U32, [OutOfBounds])
decode_u32_le = U32.from_le_bytes

decode_u64_le : List(U8), U64 -> Try(U64, [OutOfBounds])
decode_u64_le = U64.from_le_bytes

expect decode_u16_le([0x34, 0x12], 0) == Ok(0x1234)
expect decode_u32_le([0x78, 0x56, 0x34, 0x12], 0) == Ok(0x12345678)
expect decode_u64_le([0xF0, 0xDE, 0xBC, 0x9A, 0x78, 0x56, 0x34, 0x12], 0) == Ok(0x123456789ABCDEF0)

IndexAdmissionError : [IndexCollision({ at : U64, path : Str }), IndexUnavailable]

EntryObserver(issue) : [IgnoreEntries, ObserveEntries((U64, Zip.Method, U64, U64 -> Try({}, issue)))]

EntryValidation(issue) : Try({}, { at : U64, issue : issue })

no_entry_observer : EntryObserver({})
no_entry_observer = IgnoreEntries

caseless_key_text : Str -> Str
caseless_key_text = |text| {
	bytes = text.to_utf8()
	if bytes.any(|b| b >= 'A' and b <= 'Z') {
		Str.from_utf8_lossy(bytes.map(|b| if (b >= 'A' and b <= 'Z') b + 32 else b))
	} else {
		text
	}
}

# Short keys keep all normalized bytes inline. During the ZIP scan we can
# read their bytes directly from the already validated central filename.
CaselessKey :: { value : [Packed(U64, U64, U64), PackedWide(U64, U64, U64, U64), Text(Str)] }.{
	from_path : Str -> CaselessKey
	from_path = |path| {
		length = path.count_utf8_bytes()
		if length >= 16 and length <= 31 {
			CaselessKey.pack(path.to_utf8(), 0, length)
		} else {
			{ value: Text(caseless_key_text(path)) }
		}
	}

	from_archive : Str, List(U8), U64 -> CaselessKey
	from_archive = |path, bytes, name_start| {
		length = path.count_utf8_bytes()
		if length >= 16 and length <= 31 {
			CaselessKey.pack(bytes, name_start, length)
		} else {
			{ value: Text(caseless_key_text(path)) }
		}
	}

	pack : List(U8), U64, U64 -> CaselessKey
	pack = |bytes, start, length| {
		first = U8x16.load(bytes, start) ?? crash "roc-zip bug: short path prefix out of bounds"
		last = U8x16.load(bytes, start + (length - 16)) ?? crash "roc-zip bug: short path suffix out of bounds"
		prefix = lower_ascii_lanes(first).to_u128_bits()
		prefix_low = prefix.to_u64_wrap()
		prefix_high = prefix.shr_zf_wrap(64).to_u64_wrap()
		tail = lower_ascii_lanes(last).to_u128_bits()
		# Through width 31 the first 16 bytes and the suffix share at
		# least one byte. Store the length in the overlap.
		if length <= 23 {
			suffix = tail.shr_zf_wrap(64).to_u64_wrap()
			{ value: Packed(prefix_low, prefix_high, suffix.bitwise_and(0xFFFF_FFFF_FFFF_FF00).bitwise_or(length)) }
		} else {
			suffix = tail.shr_zf_wrap(8).shl_wrap(8).bitwise_or(length.to_u128())
			{ value: PackedWide(prefix_low, prefix_high, suffix.to_u64_wrap(), suffix.shr_zf_wrap(64).to_u64_wrap()) }
		}
	}

	is_eq : CaselessKey, CaselessKey -> Bool
	is_eq = |left, right| left.value == right.value

	to_hash : CaselessKey, Hasher -> Hasher
	to_hash = |key, hasher|
		match key.value {
			Packed(prefix_low, prefix_high, suffix) => hasher.write_u128(join_words(prefix_low, prefix_high)).write_u64(suffix)
			PackedWide(prefix_low, prefix_high, suffix_low, suffix_high) =>
				hasher.write_u128(join_words(prefix_low, prefix_high)).write_u128(join_words(suffix_low, suffix_high))
			Text(name) => name.to_hash(hasher)
		}
}

# Keep dictionary entries 64-bit aligned, while feeding the hasher the
# same 128-bit words as the packed representation.
join_words : U64, U64 -> U128
join_words = |low, high| low.to_u128().bitwise_or(high.to_u128().shl_wrap(64))

lower_ascii_lanes : U8x16 -> U8x16
lower_ascii_lanes = |block| {
	delta = block.minus_wrap(U8x16.splat('A'))
	uppercase = U8x16.splat(26).gt_lanes(delta)
	block.bitwise_or(uppercase.bitwise_and(U8x16.splat(32)))
}

CaselessIndex : [Keyed(Dict(CaselessKey, U64)), Ordinals(OrdinalIndex)]

OrdinalIndex : List(U64)

OrdinalProbe : [Found(U64), EmptyAt(U64), Exhausted]

ordinal_max_entries : U64
ordinal_max_entries = 131_072

# Keep ordinals below the low-word sentinel and use a power-of-two table.
# The real archive count is bounded by the source length by the ZIP scanner.
new_ordinal_index : U64 -> Try(OrdinalIndex, [IndexUnavailable])
new_ordinal_index = |count| {
	if count == 0 or count > ordinal_max_entries {
		return Err(IndexUnavailable)
	}
	# Keep the table at most half full so the bounded linear probe has
	# room even at the top of each power-of-two capacity class.
	desired = count * 2
	slot_count = U64.shl_wrap(1, 64 - (desired - 1).count_leading_zero_bits())
	Ok(List.repeat(0.U64, slot_count))
}

# Mix all packed bytes and the encoded length. Slot lookup still verifies
# the complete path and the probe limit leaves poor distributions bounded.
mix_ordinal_hash : U64 -> U64
mix_ordinal_hash = |value| {
	first = value.bitwise_xor(value.shr_zf_wrap(30)).times_wrap(0xBF58_476D_1CE4_E5B9)
	second = first.bitwise_xor(first.shr_zf_wrap(27)).times_wrap(0x94D0_49BB_1331_11EB)
	second.bitwise_xor(second.shr_zf_wrap(31))
}

ordinal_hash : CaselessKey -> U64
ordinal_hash = |key|
	match key.value {
		Packed(a, b, c) => mix_ordinal_hash(a.bitwise_xor(b.times_wrap(0x9E37_79B9_7F4A_7C15)).bitwise_xor(c.times_wrap(0xC2B2_AE3D_27D4_EB4F)))
		PackedWide(a, b, c, d) => mix_ordinal_hash(a.bitwise_xor(b.times_wrap(0x9E37_79B9_7F4A_7C15)).bitwise_xor(c.times_wrap(0xC2B2_AE3D_27D4_EB4F)).bitwise_xor(d.times_wrap(0x1656_67B1_9E37_79F9)))
		Text(name) => ordinal_text_hash(name.to_utf8(), 0, name.count_utf8_bytes())
	}

# The ordinal index reads the already validated name range directly.
# The keyed reader still keeps its normalized string for equality/hashing.
ordinal_hash_at : List(U8), U64, U64 -> U64
ordinal_hash_at = |bytes, start, length|
	if length >= 16 and length <= 31 {
		ordinal_hash(CaselessKey.pack(bytes, start, length))
	} else {
		ordinal_text_hash(bytes, start, length)
	}

# Fold the raw name while reading it. Accumulate the two little-endian
# words in each block independently so their updates can run in parallel.
ordinal_text_hash : List(U8), U64, U64 -> U64
ordinal_text_hash = |bytes, start, length| {
	end = start + length
	var $even = length.bitwise_xor(0xD6E8_FEB8_6659_FD93)
	var $odd = 0xA076_1D64_78BD_642F.U64
	var $at = start
	while end - $at >= 16 {
		block = U8x16.load(bytes, $at) ?? crash "roc-zip bug: path hash block out of bounds"
		folded = lower_ascii_lanes(block).to_u128_bits()
		$even = $even.bitwise_xor(folded.to_u64_wrap()).times_wrap(0x9E37_79B9_7F4A_7C15)
		$odd = $odd.bitwise_xor(folded.shr_zf_wrap(64).to_u64_wrap()).times_wrap(0x1656_67B1_9E37_79F9)
		$at = $at + 16
	}
	if end - $at >= 8 {
		word = U64.from_le_bytes(bytes, $at) ?? crash "roc-zip bug: path hash word out of bounds"
		$even = $even.bitwise_xor(fold_ascii_word(word)).times_wrap(0x9E37_79B9_7F4A_7C15)
		$at = $at + 8
	}
	tail_length = end - $at
	if tail_length == 0 {
		return finish_ordinal_text_hash($even, $odd, 0)
	}
	if length >= 8 {
		# Read the final word within the filename and discard its bytes
		# already hashed above. The remaining bytes occupy the low bits.
		word = U64.from_le_bytes(bytes, end - 8) ?? crash "roc-zip bug: path hash tail out of bounds"
		tail = fold_ascii_word(word).shr_zf_wrap(((8 - tail_length) * 8).to_u8_wrap())
		return finish_ordinal_text_hash($even, $odd, tail)
	}
	var $tail = 0.U64
	var $shift = 0.U8
	while $at < end {
		byte = bytes.get($at) ?? crash "roc-zip bug: path hash byte out of bounds"
		folded = if (byte >= 'A' and byte <= 'Z') byte + 32 else byte
		$tail = $tail.bitwise_or(folded.to_u64().shl_wrap($shift))
		$shift = $shift + 8
		$at = $at + 1
	}
	finish_ordinal_text_hash($even, $odd, $tail)
}

finish_ordinal_text_hash : U64, U64, U64 -> U64
finish_ordinal_text_hash = |even, odd, tail| {
	shifted = odd.shl_wrap(1).bitwise_or(odd.shr_zf_wrap(63))
	mix_ordinal_hash(even.bitwise_xor(shifted).bitwise_xor(tail.times_wrap(0xC2B2_AE3D_27D4_EB4F)))
}

fold_ascii_word : U64 -> U64
fold_ascii_word = |word|
	lower_ascii_lanes(U8x16.from_u128_bits(word.to_u128())).to_u128_bits().to_u64_wrap()

ordinal_probe : List(U64), List(Zip.Entry), Str, U64 -> OrdinalProbe
ordinal_probe = |slots, entries, path, hash|
	ordinal_probe_matching(slots, hash, {}, entries, path, |_, records, at, name| record_name_matches(records, at, name))

record_name_matches : List(Zip.Entry), U64, Str -> Bool
record_name_matches = |entries, at, path| {
	original = entries.get(at) ?? crash "roc-zip bug: ordinal points to an absent entry"
	path.caseless_ascii_equals(original.path)
}

# Offsets are retained only after the full record has been validated.
# For a hash hit, compare the prior entry's name without re-reading its
# local header or constructing the rest of an Entry.
offset_name_matches : List(U8), List(U64), U64, Str -> Bool
offset_name_matches = |bytes, offsets, at, path| {
	offset = offsets.get(at) ?? crash "roc-zip bug: ordinal points to an absent offset"
	length = decode_u16_le(bytes, offset + 28) ?? crash "roc-zip bug: invalid validated filename length"
	if length.to_u64() != path.count_utf8_bytes() {
		return Bool.False
	}
	name = Str.from_utf8(bytes.sublist({ start: offset + central_header_len, len: length.to_u64() })) ?? crash "roc-zip bug: invalid validated filename"
	path.caseless_ascii_equals(name)
}

entry_from_offset : List(U8), U64 -> Zip.Entry
entry_from_offset = |bytes, offset| {
	record = read_central_record(bytes, offset) ?? crash "roc-zip bug: invalid validated entry offset"
	record.entry
}

# Thread the name and its source separately so an admission need not own
# them in a freshly captured function before it reaches a fingerprint hit.
ordinal_probe_matching : List(U64), U64, source, records, name, (source, records, U64, name -> Bool) -> OrdinalProbe
ordinal_probe_matching = |slots, hash, source, records, name, matches| {
	mask = slots.len() - 1
	fingerprint = hash.shr_zf_wrap(32)
	var $at = hash.bitwise_and(mask)
	var $remaining = 64
	while $remaining > 0 {
		word = slots.get($at) ?? crash "roc-zip bug: ordinal slot out of bounds"
		if word == 0 {
			return EmptyAt($at)
		}
		if word.shr_zf_wrap(32) == fingerprint {
			original_at = word.bitwise_and(0xFFFF_FFFF) - 1
			if matches(source, records, original_at, name) {
				return Found(original_at)
			}
		}
		$at = ($at + 1).bitwise_and(mask)
		$remaining = $remaining - 1
	}
	Exhausted
}

admit_ordinal : OrdinalIndex, List(Zip.Entry), Str, U64, U64 -> Try(OrdinalIndex, IndexAdmissionError)
admit_ordinal = |slots, records, path, position, hash|
	admit_ordinal_matching(slots, position, hash, {}, records, path, |_, name| name, |_, entries, at, name| record_name_matches(entries, at, name))

admit_ordinal_matching : OrdinalIndex, U64, U64, source, records, name, (source, name -> Str), (source, records, U64, name -> Bool) -> Try(OrdinalIndex, IndexAdmissionError)
admit_ordinal_matching = |slots, position, hash, source, records, name, collision_path, matches| {
	# The ordinal scan only admits counts up to ordinal_max_entries, so
	# position + 1 fits in the low word and never equals the empty sentinel.
	home = hash.bitwise_and(slots.len() - 1)
	first = slots.get(home) ?? crash "roc-zip bug: ordinal home slot out of bounds"
	at = if first == 0 {
		home
	} else {
		match ordinal_probe_matching(slots, hash, source, records, name, matches) {
			Found(_) => return Err(IndexCollision({ at: position, path: collision_path(source, name) }))
			Exhausted => return Err(IndexUnavailable)
			EmptyAt(slot) => slot
		}
	}
	word = hash.bitwise_and(0xFFFF_FFFF_0000_0000).bitwise_or(position + 1)
	updated = slots.set(at, word) ?? crash "roc-zip bug: ordinal slot out of bounds"
	Ok(updated)
}

caseless_position : CaselessIndex, List(Zip.Entry), Str -> Try(U64, [KeyNotFound])
caseless_position = |index, entries, path|
	match index {
		Keyed(keys) => keys.get(CaselessKey.from_path(path))
		Ordinals(slots) => {
			hash = ordinal_hash_at(path.to_utf8(), 0, path.count_utf8_bytes())
			match ordinal_probe(slots, entries, path, hash) {
				Found(at) => Ok(at)
				_ => Err(KeyNotFound)
			}
		}
	}

CaselessRecords(issue) : { records : List(Zip.Entry), index : CaselessIndex, validation : EntryValidation(issue) }

CaselessReadError : [CannotRead(Zip.ExtractError), IndexCollision({ at : U64, path : Str }), IndexUnavailable]

read_caseless_records : List(U8), EntryObserver(issue) -> Try(CaselessRecords(issue), CaselessReadError)
read_caseless_records = |bytes, observer| {
	location = find_central_directory(bytes) ? CannotRead
	if location.count > 0 and location.count <= ordinal_max_entries {
		match scan_records(
			bytes,
			location,
			observer,
			new_ordinal_index,
			read_filename,
			|entry, _| entry,
			|index, records, path, position, name_start| {
				hash = ordinal_hash_at(bytes, name_start, path.count_utf8_bytes())
				admit_ordinal(index, records, path, position, hash)
			},
		) {
			Ok({ records, index, validation }) => return Ok({ records, index: Ordinals(index), validation })
			Err(CannotRead(error)) => return Err(CannotRead(error))
			Err(IndexCollision(collision)) => return Err(IndexCollision(collision))
			Err(IndexUnavailable) => {}
		}
	}
	read_caseless_keyed_records(bytes, location, observer)
}

read_caseless_keyed_records : List(U8), CentralLocation, EntryObserver(issue) -> Try(CaselessRecords(issue), CaselessReadError)
read_caseless_keyed_records = |bytes, location, observer| {
	{ records, index, validation } = scan_records(
		bytes,
		location,
		observer,
		|capacity| Ok(Dict.with_capacity(capacity)),
		read_filename,
		|entry, _| entry,
		|keys, _, path, position, name_start| {
			inserted = keys.insert(CaselessKey.from_archive(path, bytes, name_start), position)
			if (inserted.len() == position) Err(IndexCollision({ at: position, path })) else Ok(inserted)
		},
	)?
	Ok({ records, index: Keyed(index), validation })
}

# Read the records in central-directory order. The private index receives
# records through the current one, but only earlier records have slots.
scan_records : List(U8), CentralLocation, EntryObserver(issue), (U64 -> Try(index, [IndexUnavailable])), (List(U8), U64, U64 -> Try(path, Zip.ExtractError)), (CentralEntry(path), U64 -> record), (index, List(record), path, U64, U64 -> Try(index, IndexAdmissionError)) -> Try({ records : List(record), index : index, validation : EntryValidation(issue) }, CaselessReadError)
scan_records = |bytes, location, observer, new_index, decode_name, retain, insert| {
	# The count is the archive's claim. Each record takes at least 46
	# bytes, so the bytes after the directory's start bound the real one.
	room = bytes.len().minus_saturated(location.offset) // central_header_len
	capacity = location.count.min(room)
	index = new_index(capacity)?
	scan_records_from(bytes, location.offset, location.count, List.with_capacity(capacity), index, observer, decode_name, retain, insert)
}

scan_records_from : List(U8), U64, U64, List(record), index, EntryObserver(issue), (List(U8), U64, U64 -> Try(path, Zip.ExtractError)), (CentralEntry(path), U64 -> record), (index, List(record), path, U64, U64 -> Try(index, IndexAdmissionError)) -> Try({ records : List(record), index : index, validation : EntryValidation(issue) }, CaselessReadError)
scan_records_from = |bytes, offset, remaining, records, index, observer, decode_name, retain, insert| {
	var $records = records
	var $index = index
	var $offset = offset
	var $remaining = remaining
	while $remaining > 0 {
		{ entry, next, name_length } = read_central_with(bytes, $offset, decode_name) ? CannotRead
		position = $records.len()
		path = entry.path
		method = entry.method
		compressed_size = entry.compressed_size
		uncompressed_size = entry.uncompressed_size
		$records = $records.append(retain(entry, $offset))
		$index = insert($index, $records, path, position, $offset + central_header_len)?
		match observer {
			ObserveEntries(inspect) => {
				match inspect(name_length, method, compressed_size, uncompressed_size) {
					Err(issue) => {
						# Finish ZIP validation before reporting the first observer issue.
						completed = scan_records_rest(bytes, next, $remaining - 1, $records, $index, decode_name, retain, insert)?
						return Ok({ records: completed.records, index: completed.index, validation: Err({ at: position, issue }) })
					}
					Ok({}) => {}
				}
			}
			IgnoreEntries => {}
		}
		$offset = next
		$remaining = $remaining - 1
	}
	Ok({ records: $records, index: $index, validation: Ok({}) })
}

scan_records_rest : List(U8), U64, U64, List(record), index, (List(U8), U64, U64 -> Try(path, Zip.ExtractError)), (CentralEntry(path), U64 -> record), (index, List(record), path, U64, U64 -> Try(index, IndexAdmissionError)) -> Try({ records : List(record), index : index }, CaselessReadError)
scan_records_rest = |bytes, offset, remaining, records, index, decode_name, retain, insert| {
	var $records = records
	var $index = index
	var $offset = offset
	var $remaining = remaining
	while $remaining > 0 {
		{ entry, next, .. } = read_central_with(bytes, $offset, decode_name) ? CannotRead
		position = $records.len()
		path = entry.path
		$records = $records.append(retain(entry, $offset))
		$index = insert($index, $records, path, position, $offset + central_header_len)?
		$offset = next
		$remaining = $remaining - 1
	}
	Ok({ records: $records, index: $index })
}

# The first observer issue leaves later records and ZIP errors observable.
expect {
	bytes = Zip.create([{ path: "A", content: [1] }, { path: "BB", content: [2] }, { path: "C", content: [3] }], None)?
	location = find_central_directory(bytes)?
	first = read_central_record(bytes, location.offset)?
	second = read_central_record(bytes, first.next)?
	observe = |length, _, _, _| Err(length)
	valid = Zip.read_ascii_caseless_directory(bytes, observe)?
	truncated = set_u32_le(bytes, second.next + 20, 0x4000_0000)
	duplicate = set_u8(bytes, second.next + central_header_len, 'A')
	case_alias = set_u8(bytes, second.next + central_header_len, 'a')
	valid.validation == Err({ at: 0, issue: 1 })
		and valid.directory.position("c") == Ok(2)
		and (
			match Zip.read_ascii_caseless_directory(truncated, observe) {
				Err(CannotRead(TruncatedArchive)) => Bool.True
				_ => Bool.False
			}
		)
		and (
			match Zip.read_ascii_caseless_directory(duplicate, observe) {
				Err(CannotRead(DuplicatePath("A"))) => Bool.True
				_ => Bool.False
			}
		)
		and (
			match Zip.read_ascii_caseless_directory(case_alias, observe) {
				Err(CaseClash({ at, .. })) => at == 2
				_ => Bool.False
			}
		)
}

# Where the central directory starts and how many records it claims.
#
# The ZIP64 end of central directory record is consulted only when a field of
# the classic record holds its sentinel, as the format specifies. Otherwise
# the 20 bytes before the classic record belong to the last central record,
# where a name or extra field can hold the locator's signature by chance or
# on purpose. A sentinel with no locator is read as the value it is.
CentralLocation : { offset : U64, count : U64 }

find_central_directory : List(U8) -> Try(CentralLocation, Zip.ExtractError)
find_central_directory = |bytes|
	match find_end_of_central_dir(bytes) {
		Ok(eocd_offset) => {
			count = decode_u16_le(bytes, eocd_offset + 10) ? |_| TruncatedArchive
			size = decode_u32_le(bytes, eocd_offset + 12) ? |_| TruncatedArchive
			offset = decode_u32_le(bytes, eocd_offset + 16) ? |_| TruncatedArchive
			sentinel = count == 0xFFFF or size == 0xFFFFFFFF or offset == 0xFFFFFFFF
			if sentinel and has_zip64_locator(bytes, eocd_offset) {
				# The locator stores the ZIP64 end of central directory
				# record's offset 8 bytes into its 20-byte record.
				zip64_offset = decode_u64_le(bytes, eocd_offset - 12) ? |_| TruncatedArchive
				sig = decode_u32_le(bytes, zip64_offset) ? |_| TruncatedArchive
				if sig != zip64_eocd_sig {
					Err(InvalidSignature)
				} else {
					zip64_count = decode_u64_le(bytes, zip64_offset + 32) ? |_| TruncatedArchive
					zip64_dir_offset = decode_u64_le(bytes, zip64_offset + 48) ? |_| TruncatedArchive
					Ok({ offset: zip64_dir_offset, count: zip64_count })
				}
			} else {
				Ok({ offset: offset.to_u64(), count: count.to_u64() })
			}
		}
		Err(NotFound) =>
		# No central directory. If the bytes start like a ZIP entry,
		# the archive was probably cut off; otherwise it's not a ZIP.
			match decode_u32_le(bytes, 0) {
				Ok(sig) =>
					if sig == local_file_header_sig {
						Err(TruncatedArchive)
					} else {
						Err(InvalidSignature)
					}
				Err(_) => Err(InvalidSignature)
			}
	}

# Find the end of central directory record by scanning backwards from the end
# of the archive (it's followed by a variable-length comment, so its position
# isn't fixed). A candidate only counts if its comment length field points
# exactly at the end of the bytes, which guards against the signature
# appearing by chance inside file content. The comment is at most 65535
# bytes, so the scan never looks further back than that.
find_end_of_central_dir : List(U8) -> Try(U64, [NotFound])
find_end_of_central_dir = |bytes| {
	len = bytes.len()
	if len < end_of_central_dir_len {
		return Err(NotFound)
	}
	lowest = len.minus_saturated(max_end_of_central_dir_distance)
	var $offset = len - end_of_central_dir_len
	while $offset >= lowest {
		is_eocd =
			match decode_u32_le(bytes, $offset) {
				Ok(sig) if sig == end_of_central_dir_sig =>
					match decode_u16_le(bytes, $offset + 20) {
						Ok(comment_len) => $offset + end_of_central_dir_len + comment_len.to_u64() == len
						Err(_) => Bool.False
					}
				_ => Bool.False
			}
		if is_eocd {
			return Ok($offset)
		}
		if $offset == 0 {
			return Err(NotFound)
		}
		$offset = $offset - 1
	}
	Err(NotFound)
}

# A ZIP64 archive places a ZIP64 end of central directory locator directly
# before the end of central directory record.
has_zip64_locator : List(U8), U64 -> Bool
has_zip64_locator = |bytes, eocd_offset|
	if eocd_offset < 20 {
		Bool.False
	} else {
		match decode_u32_le(bytes, eocd_offset - 20) {
			Ok(sig) => sig == zip64_eocd_locator_sig
			Err(_) => Bool.False
		}
	}

# Read the central directory record at `offset`, which is the authoritative
# index of the archive. The sizes and CRCs stored here are correct even for
# streamed archives, whose local headers contain zeros (with the real values
# in data descriptors after each entry's content).
read_central_record : List(U8), U64 -> Try({ entry : Zip.Entry, next : U64 }, Zip.ExtractError)
read_central_record = |bytes, offset|
	read_central_with(bytes, offset, read_filename).map_ok(|{ entry, next, .. }| { entry, next })

CentralEntry(path) : {
	path : path,
	method : Zip.Method,
	crc : U32,
	compressed_size : U64,
	uncompressed_size : U64,
	data_offset : U64,
	mode : Zip.UnixMode,
	modified : Zip.DosTime,
}

# Both scan variants validate the same wire fields before constructing the
# applicable in-memory record. Only the representation of the name differs.
read_central_with : List(U8), U64, (List(U8), U64, U64 -> Try(path, Zip.ExtractError)) -> Try({ entry : CentralEntry(path), next : U64, name_length : U64 }, Zip.ExtractError)
read_central_with = |bytes, offset, decode_name| {
	# Central directory header layout:
	# 0-3: signature
	# 4-5: version made by, its high byte the host system
	# 10-11: compression method
	# 12-13: last mod time
	# 14-15: last mod date
	# 16-19: crc32
	# 20-23: compressed size
	# 24-27: uncompressed size
	# 28-29: filename length
	# 30-31: extra field length
	# 32-33: comment length
	# 38-41: external file attributes, the Unix mode in the high 16 bits
	# 42-45: offset of local header
	# 46+: filename, extra field, comment
	sig = decode_u32_le(bytes, offset) ? |_| TruncatedArchive
	if sig != central_dir_header_sig {
		return Err(InvalidSignature)
	}
	# Read fixed fields in groups after the signature check. Each
	# checked load stays within the original 46-byte fixed header.
	versions_and_method = decode_u64_le(bytes, offset + 4) ? |_| TruncatedArchive
	timestamp_and_crc = decode_u64_le(bytes, offset + 12) ? |_| TruncatedArchive
	sizes = decode_u64_le(bytes, offset + 20) ? |_| TruncatedArchive
	lengths = decode_u64_le(bytes, offset + 28) ? |_| TruncatedArchive
	attributes_and_offset = decode_u64_le(bytes, offset + 38) ? |_| TruncatedArchive

	made_by = versions_and_method.to_u16_wrap()
	method = versions_and_method.shr_zf_wrap(48).to_u16_wrap()
	time = timestamp_and_crc.to_u16_wrap()
	date = timestamp_and_crc.shr_zf_wrap(16).to_u16_wrap()
	crc = timestamp_and_crc.shr_zf_wrap(32).to_u32_wrap()
	compressed_size = sizes.to_u32_wrap()
	uncompressed_size = sizes.shr_zf_wrap(32).to_u32_wrap()
	filename_len = lengths.to_u16_wrap()
	extra_len = lengths.shr_zf_wrap(16).to_u16_wrap()
	comment_len = lengths.shr_zf_wrap(32).to_u16_wrap()
	external = attributes_and_offset.to_u32_wrap()
	local_header_offset = attributes_and_offset.shr_zf_wrap(32).to_u32_wrap()

	name_start = offset + central_header_len
	name_length = filename_len.to_u64()
	path = decode_name(bytes, name_start, name_length)?
	extra_start = name_start + name_length
	resolved = if uncompressed_size == 0xFFFF_FFFF or compressed_size == 0xFFFF_FFFF or local_header_offset == 0xFFFF_FFFF {
		read_zip64_values(bytes, extra_start, extra_len.to_u64(), { uncompressed_size, compressed_size, local_header_offset })?
	} else {
		{ uncompressed_size: uncompressed_size.to_u64(), compressed_size: compressed_size.to_u64(), local_header_offset: local_header_offset.to_u64() }
	}
	data_offset = match local_data_offset(bytes, resolved.local_header_offset) {
		Ok(data) => data
		Err(InvalidSignature) => return Err(InvalidSignature)
		Err(TruncatedArchive) => return Err(TruncatedArchive)
	}
	if data_offset.plus_saturated(resolved.compressed_size) > bytes.len() {
		return Err(TruncatedArchive)
	}
	Ok({
		entry: {
			path,
			method: method_from_code(method),
			crc,
			compressed_size: resolved.compressed_size,
			uncompressed_size: resolved.uncompressed_size,
			data_offset,
			mode: unix_mode(made_by, external),
			modified: { date, time },
		},
		next: extra_start + extra_len.to_u64() + comment_len.to_u64(),
		name_length,
	})
}

read_filename : List(U8), U64, U64 -> Try(Str, Zip.ExtractError)
read_filename = |bytes, start, length| {
	filename = bytes.sublist({ start, len: length })
	if filename.len() != length {
		return Err(TruncatedArchive)
	}
	Str.from_utf8(filename).map_err(|_| InvalidFilename)
}

read_filename_length : List(U8), U64, U64 -> Try(U64, Zip.ExtractError)
read_filename_length = |bytes, start, length| {
	if length > bytes.len().minus_saturated(start) {
		return Err(TruncatedArchive)
	}
	if ascii_filename(bytes, start, length) {
		Ok(length)
	} else {
		read_filename(bytes, start, length).map_ok(|_| length)
	}
}

# Complete names made of ASCII bytes are valid UTF-8. Validate everything
# else with the original decoder. The range has passed the length check.
ascii_filename : List(U8), U64, U64 -> Bool
ascii_filename = |bytes, start, length| {
	end = start + length
	var $at = start
	if length >= 16 {
		last = end - 16
		while $at < last {
			block = U8x16.load(bytes, $at) ?? crash "roc-zip bug: filename block out of bounds"
			if block.to_u128_bits().bitwise_and(0x8080_8080_8080_8080_8080_8080_8080_8080) != 0 {
				return Bool.False
			}
			$at = $at + 16
		}
		tail = U8x16.load(bytes, last) ?? crash "roc-zip bug: filename tail out of bounds"
		return tail.to_u128_bits().bitwise_and(0x8080_8080_8080_8080_8080_8080_8080_8080) == 0
	}
	while $at < end {
		byte = bytes.get($at) ?? crash "roc-zip bug: filename byte out of bounds"
		if byte >= 0x80 {
			return Bool.False
		}
		$at = $at + 1
	}
	Bool.True
}

offset_raw_name_matches : List(U8), List(U64), U64, U64, U64 -> Bool
offset_raw_name_matches = |bytes, offsets, at, start, length| {
	offset = offsets.get(at) ?? crash "roc-zip bug: ordinal points to an absent offset"
	previous_length = decode_u16_le(bytes, offset + 28) ?? crash "roc-zip bug: invalid validated filename length"
	if previous_length.to_u64() != length {
		return Bool.False
	}
	previous = offset + central_header_len
	var $index = 0.U64
	while length - $index >= 16 {
		left = U8x16.load(bytes, previous + $index) ?? crash "roc-zip bug: previous filename block out of bounds"
		right = U8x16.load(bytes, start + $index) ?? crash "roc-zip bug: filename block out of bounds"
		if lower_ascii_lanes(left).to_u128_bits() != lower_ascii_lanes(right).to_u128_bits() {
			return Bool.False
		}
		$index = $index + 16
	}
	while $index < length {
		left = bytes.get(previous + $index) ?? crash "roc-zip bug: previous filename byte out of bounds"
		right = bytes.get(start + $index) ?? crash "roc-zip bug: filename byte out of bounds"
		if lower_ascii_byte(left) != lower_ascii_byte(right) {
			return Bool.False
		}
		$index = $index + 1
	}
	Bool.True
}

lower_ascii_byte : U8 -> U8
lower_ascii_byte = |byte| if (byte >= 'A' and byte <= 'Z') byte + 32 else byte

# A complete bad signature is reported even if the rest of its header is absent.
expect {
	central = [0x50, 0x4B, 0x01, 0x02].concat(List.repeat(0.U8, 42))
	local = [0x50, 0x4B, 0x03, 0x04].concat(List.repeat(0.U8, 26))
	var $length = 0.U64
	var $valid = Bool.True
	while $length < central.len() {
		$valid = $valid and read_central_record(central.take_first($length), 0).map_ok(|_| {}) == Err(TruncatedArchive)
		if $length < local.len() {
			$valid = $valid and local_data_offset(local.take_first($length), 0) == Err(TruncatedArchive)
		}
		$length = $length + 1
	}
	$valid
		and read_central_record([0, 0, 0, 0], 0).map_ok(|_| {}) == Err(InvalidSignature)
		and local_data_offset([0, 0, 0, 0], 0) == Err(InvalidSignature)
		and local_data_offset(local, 0xFFFF_FFFF_FFFF_FFFF) == Err(TruncatedArchive)
		and local_data_offset(local, 0xFFFF_FFFF_FFFF_FFFC) == Err(TruncatedArchive)
}

# Read distinct values from grouped metadata, including a nonzero local
# offset, and still use the filename length from that local header.
expect {
	archive = Zip.create([{ path: "prefix", content: [0] }, { path: "entry", content: [1, 2] }], None)?
	entries = Zip.entries(archive)?
	original = entries.get(1)?
	central = find_central_directory(archive)?
	first = read_central_record(archive, central.offset)?
	at = first.next

	with_host = set_u16_le(archive, at + 4, 0x0314)
	with_method = set_u16_le(with_host, at + 10, 0x005D)
	with_time = set_u16_le(with_method, at + 12, 0x1234)
	with_date = set_u16_le(with_time, at + 14, 0x6B4D)
	with_crc = set_u32_le(with_date, at + 16, 0x89AB_CDEF)
	with_size = set_u32_le(with_crc, at + 24, 0x0012_3456)
	with_name = set_u16_le(with_size, at + 28, 2)
	with_extra = set_u16_le(with_name, at + 30, 1)
	with_comment = set_u16_le(with_extra, at + 32, 2)
	with_mode = set_u32_le(with_comment, at + 38, 0x81A4_0021)

	record = read_central_record(with_mode, at)?
	record.entry == {
		..original,
		path: "en",
		method: Other(0x005D),
		modified: { time: 0x1234, date: 0x6B4D },
		crc: 0x89AB_CDEF,
		uncompressed_size: 0x0012_3456,
		mode: Unix(0x81A4),
	} and record.next == at + 46 + 5
}

# The Unix mode a record made on Unix or OS X keeps in the high 16 bits of its
# external attributes.
unix_mode : U16, U32 -> Zip.UnixMode
unix_mode = |made_by, external| {
	host = made_by.shr_zf_wrap(8)
	if host == host_unix or host == host_osx {
		Unix(external.shr_zf_wrap(16).to_u16_wrap())
	} else {
		NotRecorded
	}
}

# The year, month and day of a count of days since 1970-01-01, for days on
# or after it (Howard Hinnant's `civil_from_days`).
civil_from_days : U64 -> { year : U64, month : U64, day : U64 }
civil_from_days = |days| {
	z = days + 719_468
	era = z // 146_097
	doe = z - era * 146_097
	yoe = (doe - doe // 1460 + doe // 36_524 - doe // 146_096) // 365
	doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
	mp = (5 * doy + 2) // 153
	day = doy - (153 * mp + 2) // 5 + 1
	month = if mp < 10 {
		mp + 3
	} else {
		mp - 9
	}
	year = yoe + era * 400 + (
		if month <= 2 {
			1
		} else {
			0
		}
	)
	{ year, month, day }
}

# 32-bit central directory fields holding 0xFFFFFFFF store their real values
# in a ZIP64 extra field, in order: uncompressed size, compressed size, local
# header offset — each present only if its 32-bit field overflowed.
read_zip64_values : List(U8), U64, U64, { uncompressed_size : U32, compressed_size : U32, local_header_offset : U32 } -> Try({ uncompressed_size : U64, compressed_size : U64, local_header_offset : U64 }, Zip.ExtractError)
read_zip64_values = |bytes, extra_start, extra_len, fields| {
	data_start = find_zip64_extra_field(bytes, extra_start, extra_start + extra_len) ? |_| TruncatedArchive
	uncompressed = zip64_value(bytes, data_start, fields.uncompressed_size)?
	compressed = zip64_value(bytes, uncompressed.next, fields.compressed_size)?
	local_header = zip64_value(bytes, compressed.next, fields.local_header_offset)?
	Ok({ uncompressed_size: uncompressed.value, compressed_size: compressed.value, local_header_offset: local_header.value })
}

# A 32-bit field's real value: itself, or, when it holds the sentinel, the
# next 64-bit value in the ZIP64 extra field.
zip64_value : List(U8), U64, U32 -> Try({ value : U64, next : U64 }, Zip.ExtractError)
zip64_value = |bytes, at, field|
	if field == 0xFFFFFFFF {
		value = decode_u64_le(bytes, at) ? |_| TruncatedArchive
		Ok({ value, next: at + 8 })
	} else {
		Ok({ value: field.to_u64(), next: at })
	}

# Walk the (id, size, data) blocks of an extra field region looking for the
# ZIP64 block, returning the offset of its data.
find_zip64_extra_field : List(U8), U64, U64 -> Try(U64, [NotFound])
find_zip64_extra_field = |bytes, start, end| {
	var $pos = start
	while $pos + 4 <= end {
		id = decode_u16_le(bytes, $pos) ? |_| NotFound
		data_size = decode_u16_le(bytes, $pos + 2) ? |_| NotFound
		if id == zip64_extra_field_id {
			return Ok($pos + 4)
		}
		$pos = $pos + 4 + data_size.to_u64()
	}
	Err(NotFound)
}

# Where an entry's data starts, from the fixed part of its local header. The
# filename and extra field lengths must come from the local header (they can
# differ from the central directory copy).
local_data_offset : List(U8), U64 -> Try(U64, [InvalidSignature, TruncatedArchive])
local_data_offset = |bytes, local_offset| {
	sig = decode_u32_le(bytes, local_offset) ? |_| TruncatedArchive
	if sig != local_file_header_sig {
		return Err(InvalidSignature)
	}
	lengths = decode_u32_le(bytes, local_offset + 26) ? |_| TruncatedArchive
	filename_len = lengths.to_u16_wrap().to_u64()
	extra_len = lengths.shr_zf_wrap(16).to_u64()
	Ok(local_offset + local_header_len + filename_len + extra_len)
}

check_data_range : U64, Zip.Entry -> Try({}, Zip.ExtractError)
check_data_range = |byte_count, entry|
	if (entry.data_offset.plus_saturated(entry.compressed_size) > byte_count) Err(TruncatedArchive) else Ok({})

check_copy_source : U64, Zip.Entry -> Try({}, Zip.ExtractError)
check_copy_source = |byte_count, entry| {
	check_data_range(byte_count, entry)?
	if entry.method == Stored and entry.compressed_size != entry.uncompressed_size {
		Err(SizeMismatch({ path: entry.path, declared: entry.uncompressed_size }))
	} else {
		Ok({})
	}
}

# An entry's data as the archive stores it, a slice of the archive.
stored_bytes : List(U8), Zip.Entry -> Try(List(U8), Zip.ExtractError)
stored_bytes = |bytes, entry| {
	check_data_range(bytes.len(), entry)?
	Ok(bytes.sublist({ start: entry.data_offset, len: entry.compressed_size }))
}

# Inflate into a buffer reserved at the declared size, stopping there.
inflate : List(U8), Str, U64 -> Try(List(U8), Zip.ExtractError)
inflate = |data, path, declared| {
	if declared > data.len().times_saturated(max_inflate_ratio) {
		return Err(SizeMismatch({ path, declared }))
	}
	match Deflate.decompress(data, { max_output: declared, expected_size: Declared(declared) }) {
		Ok(content) if content.len() == declared => Ok(content)
		Ok(_) => Err(SizeMismatch({ path, declared }))
		Err(OutputLimitExceeded) => Err(SizeMismatch({ path, declared }))
		Err(_) => Err(InvalidCompressedData(path))
	}
}

# Concatenate byte lists, for building test archives by hand.
concat_all : List(List(U8)) -> List(U8)
concat_all = |parts| List.join(parts)

# Round-trip tests

# Single file round-trip
expect {
	original = [{ path: "test.txt", content: "Hello, World!".to_utf8() }]
	match Zip.create(original, None) {
		Ok(zip_bytes) => Zip.extract(zip_bytes) == Ok(original)
		Err(_) => Bool.False
	}
}

# Multiple files round-trip
expect {
	original = [
		{ path: "a.txt", content: "File A".to_utf8() },
		{ path: "b.txt", content: "File B".to_utf8() },
		{ path: "c.txt", content: "File C".to_utf8() },
	]
	match Zip.create(original, None) {
		Ok(zip_bytes) => Zip.extract(zip_bytes) == Ok(original)
		Err(_) => Bool.False
	}
}

# Empty content round-trip
expect {
	original = [{ path: "empty.txt", content: [] }]
	match Zip.create(original, None) {
		Ok(zip_bytes) => Zip.extract(zip_bytes) == Ok(original)
		Err(_) => Bool.False
	}
}

# Paths with directories round-trip
expect {
	original = [
		{ path: "docs/readme.md", content: "# Readme".to_utf8() },
		{ path: "src/main.roc", content: "app [main] {}".to_utf8() },
		{ path: "deep/nested/path/file.txt", content: "deep".to_utf8() },
	]
	match Zip.create(original, None) {
		Ok(zip_bytes) => Zip.extract(zip_bytes) == Ok(original)
		Err(_) => Bool.False
	}
}

# Empty archive round-trip
expect {
	original : List(Zip.ZipEntry)
	original = []
	match Zip.create(original, None) {
		Ok(zip_bytes) => Zip.extract(zip_bytes) == Ok(original)
		Err(_) => Bool.False
	}
}

# Binary content round-trip
expect {
	original = [{ path: "binary.bin", content: [0x00, 0xFF, 0x7F, 0x80, 0x01, 0xFE] }]
	match Zip.create(original, None) {
		Ok(zip_bytes) => Zip.extract(zip_bytes) == Ok(original)
		Err(_) => Bool.False
	}
}

# Structural tests

# Verify local file header signature
expect {
	match Zip.create([{ path: "x", content: [] }], None) {
		Ok(zip_bytes) => zip_bytes.sublist({ start: 0, len: 4 }) == [0x50, 0x4B, 0x03, 0x04]
		Err(_) => Bool.False
	}
}

# Verify central directory signature appears after local entries
expect {
	match Zip.create([{ path: "x", content: [] }], None) {
		# Local header (30) + filename (1) + content (0) = 31
		Ok(zip_bytes) => zip_bytes.sublist({ start: 31, len: 4 }) == [0x50, 0x4B, 0x01, 0x02]
		Err(_) => Bool.False
	}
}

# Verify end of central directory signature
expect {
	match Zip.create([{ path: "x", content: [] }], None) {
		Ok(zip_bytes) => {
			len = zip_bytes.len()
			# End of central directory is 22 bytes
			zip_bytes.sublist({ start: len - 22, len: 4 }) == [0x50, 0x4B, 0x05, 0x06]
		}
		Err(_) => Bool.False
	}
}

# Verify CRC32 is stored correctly in local header (offset 14-17)
expect {
	match Zip.create([{ path: "x", content: "123456789".to_utf8() }], None) {
		# CRC32 of "123456789" is 0xCBF43926, stored little-endian
		Ok(zip_bytes) => zip_bytes.sublist({ start: 14, len: 4 }) == [0x26, 0x39, 0xF4, 0xCB]
		Err(_) => Bool.False
	}
}

# Verify file size is stored correctly (offset 18-21 compressed, 22-25 uncompressed)
expect {
	content = "Hello".to_utf8() # 5 bytes
	match Zip.create([{ path: "x", content }], None) {
		Ok(zip_bytes) => {
			compressed_size = zip_bytes.sublist({ start: 18, len: 4 })
			uncompressed_size = zip_bytes.sublist({ start: 22, len: 4 })
			# 5 stored as little-endian U32
			compressed_size == [0x05, 0x00, 0x00, 0x00] and uncompressed_size == [0x05, 0x00, 0x00, 0x00]
		}
		Err(_) => Bool.False
	}
}

# Verify filename length is stored correctly (offset 26-27)
expect {
	match Zip.create([{ path: "test.txt", content: [] }], None) {
		Ok(zip_bytes) => zip_bytes.sublist({ start: 26, len: 2 }) == [0x08, 0x00]
		Err(_) => Bool.False
	}
}

# Verify filename is stored correctly (starts at offset 30)
expect {
	match Zip.create([{ path: "abc", content: [] }], None) {
		Ok(zip_bytes) => zip_bytes.sublist({ start: 30, len: 3 }) == [0x61, 0x62, 0x63] # "abc"
		Err(_) => Bool.False
	}
}

# Verify content is stored correctly (after header + filename)
expect {
	match Zip.create([{ path: "x", content: [0xDE, 0xAD, 0xBE, 0xEF] }], None) {
		# Header (30) + filename (1) = 31, then content
		Ok(zip_bytes) => zip_bytes.sublist({ start: 31, len: 4 }) == [0xDE, 0xAD, 0xBE, 0xEF]
		Err(_) => Bool.False
	}
}

# Verify empty archive has only end of central directory (22 bytes)
expect {
	match Zip.create([], None) {
		Ok(zip_bytes) => zip_bytes.len() == 22 and zip_bytes.sublist({ start: 0, len: 4 }) == [0x50, 0x4B, 0x05, 0x06]
		Err(_) => Bool.False
	}
}

# ZIP64 tests

# A file of 4GB or more gets sentinel sizes, version 4.5, and a ZIP64 extra
# field with the real sizes in its local header
expect {
	four_gb = 0x100000000
	header = append_local_header([], { name: [0x78], crc: 0, method: compression_method_store, compressed_len: four_gb, uncompressed_len: four_gb, meta: content_meta })
	version_ok = header.sublist({ start: 4, len: 2 }) == [45, 0]
	sizes_ok = header.sublist({ start: 18, len: 8 }) == List.repeat(0xFF, 8)
	extra_len_ok = header.sublist({ start: 28, len: 2 }) == [20, 0]
	extra_ok =
		header.sublist({ start: 31, len: 20 })
			== concat_all([
				[0x01, 0x00], # ZIP64 extra field id
				[16, 0], # Data size
				[0, 0, 0, 0, 1, 0, 0, 0], # Uncompressed size: 2^32
				[0, 0, 0, 0, 1, 0, 0, 0], # Compressed size: 2^32
			])
	version_ok and sizes_ok and extra_len_ok and extra_ok
}

# An entry whose local header sits past 4GB gets a sentinel offset in its
# central directory header, with the real offset in a ZIP64 extra field
expect {
	four_gb = 0x100000000
	dir = add_central_record({ offset: four_gb, central: [], count: 0 }, { name: [0x78], crc: 0, method: compression_method_store, compressed_len: 5, uncompressed_len: 5, meta: content_meta }, 36)
	header = dir.central
	offset_ok = header.sublist({ start: 42, len: 4 }) == List.repeat(0xFF, 4)
	next_ok = dir.offset == four_gb + 36 and dir.count == 1
	extra_ok =
		header.sublist({ start: 47, len: 12 })
			== concat_all([
				[0x01, 0x00], # ZIP64 extra field id
				[8, 0], # Data size
				[0, 0, 0, 0, 1, 0, 0, 0], # Local header offset: 2^32
			])
	offset_ok and next_ok and extra_ok
}

# The exact byte sentinel applies independently to each central field.
expect {
	sentinel = 0xFFFFFFFF.U64
	below = sentinel - 1
	base_header = { name: [0x78], crc: 0, method: compression_method_store, compressed_len: below, uncompressed_len: below, meta: content_meta }
	cases = [
		(base_header, below, []),
		({ ..base_header, compressed_len: sentinel }, below, [sentinel]),
		({ ..base_header, uncompressed_len: sentinel }, below, [sentinel]),
		(base_header, sentinel, [sentinel]),
		({ ..base_header, compressed_len: sentinel + 1, uncompressed_len: sentinel }, sentinel + 2, [sentinel, sentinel + 1, sentinel + 2]),
	]
	cases.all(
		|(fields, offset, values)| {
			dir = add_central_record({ offset, central: [], count: 0 }, fields, 36)
			header = dir.central
			extra_data = concat_all(values.map(encode_u64_le))
			expected_extra = if values.is_empty() {
				[]
			} else {
				[0x01, 0x00].concat(encode_u16_le(extra_data.len().to_u16_wrap())).concat(extra_data)
			}
			decode_u16_le(header, 6) == Ok(
				if values.is_empty() {
					version_needed
				} else {
					version_needed_zip64
				},
			)
				and decode_u32_le(header, 20) == Ok(fields.compressed_len.min(sentinel).to_u32_wrap())
				and decode_u32_le(header, 24) == Ok(fields.uncompressed_len.min(sentinel).to_u32_wrap())
				and decode_u32_le(header, 42) == Ok(offset.min(sentinel).to_u32_wrap())
				and decode_u16_le(header, 30) == Ok(expected_extra.len().to_u16_wrap())
				and header.drop_first(47) == expected_extra
				and dir.offset == offset + 36
				and dir.count == 1
		},
	)
}

# Past any of the classic limits, the end of central directory is preceded by
# a ZIP64 end of central directory record and locator
expect {
	end = append_end_records([], 70000, 100, 200)
	# ZIP64 record (56 bytes) + locator (20 bytes) + classic record (22 bytes)
	len_ok = end.len() == 98
	zip64_sig_ok = end.sublist({ start: 0, len: 4 }) == [0x50, 0x4B, 0x06, 0x06]
	count_ok = end.sublist({ start: 32, len: 8 }) == [0x70, 0x11, 0x01, 0x00, 0, 0, 0, 0] # 70000
	locator_sig_ok = end.sublist({ start: 56, len: 4 }) == [0x50, 0x4B, 0x06, 0x07]
	locator_offset_ok = end.sublist({ start: 64, len: 8 }) == [0x2C, 0x01, 0, 0, 0, 0, 0, 0] # 200 + 100
	classic_sig_ok = end.sublist({ start: 76, len: 4 }) == [0x50, 0x4B, 0x05, 0x06]
	classic_count_ok = end.sublist({ start: 84, len: 4 }) == [0xFF, 0xFF, 0xFF, 0xFF] # Sentinels
	len_ok and zip64_sig_ok and count_ok and locator_sig_ok and locator_offset_ok and classic_sig_ok and classic_count_ok
}

# Cursor tails match the copied tail across classic and ZIP64 boundaries,
# both when the central list has spare capacity and when it needs to grow.
expect {
	bytes = List.repeat(0x23.U8, 70)
	[70.U64, 100, 200].all(
		|capacity| {
			central = List.with_capacity(capacity).append_sublist(bytes, { start: 0, len: bytes.len() })
			[0.U64, 1, 65534, 65535, 65536].all(
				|count|
					[0.U64, 0xFFFF_FFFE, 0xFFFF_FFFF].all(
						|offset| {
							dir = { offset, central, count }
							finish_cursor_tail(dir) == finish_into(dir, []) and dir.central == bytes
						},
					),
			)
		},
	)
}

# Extract an archive whose central directory uses ZIP64 sentinel sizes with
# the real values in an extra field (legal even for small files)
expect Zip.extract(zip64_sentinel_archive) == Ok([{ path: "a", content: "Hi".to_utf8() }])

# Path safety tests

expect Zip.is_safe_path("docs/readme.md")
expect Zip.is_safe_path("dir/")
expect Zip.is_safe_path("..foo/bar..")
expect Zip.is_safe_path("räksmörgås.txt")
expect Zip.is_safe_path("../evil") == Bool.False
expect Zip.is_safe_path("a/../b") == Bool.False
expect Zip.is_safe_path("..") == Bool.False
expect Zip.is_safe_path("/etc/passwd") == Bool.False
expect Zip.is_safe_path("C:\\windows\\system32") == Bool.False
expect Zip.is_safe_path("a\\..\\b") == Bool.False
expect Zip.is_safe_path("") == Bool.False

# Error tests

# Empty path returns EmptyPath error
expect {
	result = Zip.create([{ path: "", content: [] }], None)
	result == Err(EmptyPath(""))
}

# Check the UTF-8 byte-count limit and the first invalid input in a batch.
expect {
	maximum = "é".repeat(32767).concat("a")
	too_long = maximum.concat("a")
	entry = { path: maximum, content: [] }
	oversize = { path: too_long, content: [] }
	added = Zip.add(Zip.writer({}), Content(entry)) ?? crash "the name fits the ZIP header"
	Zip.add(added.writer, Content(oversize)).map_ok(|_| {}) == Err(PathTooLong(too_long))
		and Zip.add(added.writer, Content(entry)).map_ok(|_| {}) == Err(DuplicatePath(maximum))
		and Zip.create([entry, oversize, entry], None) == Err(PathTooLong(too_long))
		and Zip.create([entry, entry, oversize], None) == Err(DuplicatePath(maximum))
}

# More than 65535 entries forces a ZIP64 end of central directory, which
# must round-trip
expect {
	original = List.repeat({}, 65536).map_with_index(|_, index| { path: index.to_str(), content: [] })
	match Zip.create(original, None) {
		Ok(zip_bytes) => Zip.extract(zip_bytes) == Ok(original)
		Err(_) => Bool.False
	}
}

# Truncated archive returns TruncatedArchive error
expect {
	# Just the signature, missing the rest of the header
	truncated = [0x50, 0x4B, 0x03, 0x04]
	result = Zip.extract(truncated)
	result == Err(TruncatedArchive)
}

# Invalid signature returns InvalidSignature error
expect {
	invalid = [0x00, 0x00, 0x00, 0x00]
	result = Zip.extract(invalid)
	result == Err(InvalidSignature)
}

# Build a complete single-entry archive for tests, with control over the
# compression method, the stored CRC, and the raw filename bytes.
build_test_archive : { method : U16, crc : U32, filename : List(U8), content : List(U8) } -> List(U8)
build_test_archive = |{ method, crc, filename, content }|
	build_records_archive([{ method, crc, filename, data: content, declared: content.len() }])

# Build an archive from hand-made records, each with its own declared
# uncompressed size, so tests can write what Zip.create never would: lying
# sizes and repeated names.
TestRecord : { method : U16, crc : U32, filename : List(U8), data : List(U8), declared : U64 }

build_records_archive : List(TestRecord) -> List(U8)
build_records_archive = |records| {
	var $local = []
	var $central = []
	for record in records {
		offset = $local.len()
		$local = $local
			|> put_u32(local_file_header_sig)
			|> put_u16(version_needed)
			|> put_u16(0) # General purpose bit flag
			|> put_u16(record.method)
			|> put_u16(0) # Last mod time
			|> put_u16(dos_date_1980_01_01)
			|> put_u32(record.crc)
			|> put_u32(record.data.len().to_u32_wrap()) # Compressed size
			|> put_u32(record.declared.to_u32_wrap()) # Uncompressed size
			|> put_u16(record.filename.len().to_u16_wrap())
			|> put_u16(0) # Extra field length
			.concat(record.filename)
			.concat(record.data)
		$central = $central
			|> put_u32(central_dir_header_sig)
			|> put_u16(version_needed) # Version made by
			|> put_u16(version_needed) # Version needed to extract
			|> put_u16(0) # General purpose bit flag
			|> put_u16(record.method)
			|> put_u16(0) # Last mod time
			|> put_u16(dos_date_1980_01_01)
			|> put_u32(record.crc)
			|> put_u32(record.data.len().to_u32_wrap()) # Compressed size
			|> put_u32(record.declared.to_u32_wrap()) # Uncompressed size
			|> put_u16(record.filename.len().to_u16_wrap())
			|> put_u16(0) # Extra field length
			|> put_u16(0) # File comment length
			|> put_u16(0) # Disk number start
			|> put_u16(0) # Internal file attributes
			|> put_u32(0) # External file attributes
			|> put_u32(offset.to_u32_wrap()) # Offset of local header
			.concat(record.filename)
	}
	$local.concat($central) |> append_end_records(records.len(), $central.len(), $local.len())
}

# Compressed ZIP returns CompressionNotSupported error
expect {
	# Compression method 12 = bzip2, which isn't supported
	archive = build_test_archive({ method: 12, crc: 0, filename: [0x78], content: [] })
	result = Zip.extract(archive)
	result == Err(CompressionNotSupported(12))
}

# A deflate entry with a corrupt stream returns InvalidCompressedData
expect {
	# 0x07 declares a reserved block type 11
	archive = build_test_archive({ method: 8, crc: 0, filename: [0x78], content: [0x07] })
	result = Zip.extract(archive)
	result == Err(InvalidCompressedData("x"))
}

# CRC mismatch returns CrcMismatch error
expect {
	# Stored CRC 0x12345678 doesn't match the content's actual CRC
	archive = build_test_archive({ method: 0, crc: 0x12345678, filename: [0x78], content: "Hello".to_utf8() })
	match Zip.extract(archive) {
		Err(CrcMismatch({ path: "x", expected: 0x12345678, actual: _ })) => Bool.True
		_ => Bool.False
	}
}

# Invalid UTF-8 filename returns InvalidFilename error
expect {
	archive = build_test_archive({ method: 0, crc: 0, filename: [0xFF, 0xFE], content: [] })
	result = Zip.extract(archive)
	result == Err(InvalidFilename)
}

# Streamed archives (general purpose bit 3) store zeros in the local header,
# with the real CRC and sizes in a data descriptor after the content and in
# the central directory. Extraction must use the central directory values.
expect Zip.extract(streamed_archive) == Ok([{ path: "hello.txt", content: "Hello, World!".to_utf8() }])

# Real-world interop: a store-mode archive created by Info-ZIP's `zip -0`,
# containing a directory entry and Unix timestamp/permission extra fields.
expect {
	fixture = infozip_store_fixture
	match Zip.extract(fixture) {
		Ok(entries) => {
			paths = entries.map(|e| e.path)
			contents = entries.map(|e| e.content)
			paths == ["hello.txt", "dir/", "dir/n.txt"]
				and contents == ["Hello, World!".to_utf8(), [], "nested".to_utf8()]
		}
		Err(_) => Bool.False
	}
}

# Real-world interop: a ZIP64 store-mode archive created by bsdtar, with a
# ZIP64 end of central directory record and ZIP64 extra fields.
expect {
	fixture = bsdtar_zip64_fixture
	match Zip.extract(fixture) {
		Ok(entries) => entries.map(|e| e.path) == ["hello.txt"]
			and entries.map(|e| e.content) == ["Hello, World!".to_utf8()]
		Err(_) => Bool.False
	}
}

# Compression tests

# Compressed archives round-trip and actually shrink compressible content
expect {
	text = "Compression works best when text repeats itself, repeats itself, repeats itself."
	original = [
		{ path: "a.txt", content: text.to_utf8() },
		{ path: "dir/b.txt", content: List.repeat(0x41, 5000) },
	]
	match Zip.create(original, Balanced) {
		Ok(zip_bytes) =>
			Zip.extract(zip_bytes) == Ok(original) and zip_bytes.len() < 500
		Err(_) => Bool.False
	}
}

# Every compression option round-trips the same entries
expect {
	original = [
		{ path: "a.txt", content: "Repeats itself, repeats itself, repeats itself.".to_utf8() },
		{ path: "dir/b.bin", content: List.repeat(0x42, 2000) },
	]
	round_trips = |compression|
		match Zip.create(original, compression) {
			Ok(zip_bytes) => Zip.extract(zip_bytes) == Ok(original)
			Err(_) => Bool.False
		}
	round_trips(None) and round_trips(Fastest) and round_trips(Balanced) and round_trips(Smallest)
}

# Compressed entries carry method 8 (deflate) in the local header (offset 8)
expect {
	match Zip.create([{ path: "x", content: List.repeat(0x41, 100) }], Balanced) {
		Ok(zip_bytes) => zip_bytes.sublist({ start: 8, len: 2 }) == [0x08, 0x00]
		Err(_) => Bool.False
	}
}

# Incompressible content falls back to store (method 0)
expect {
	match Zip.create([{ path: "x", content: [1, 2, 3] }], Balanced) {
		Ok(zip_bytes) => zip_bytes.sublist({ start: 8, len: 2 }) == [0x00, 0x00]
		Err(_) => Bool.False
	}
}

# Empty content compresses to a store entry and round-trips
expect {
	original = [{ path: "empty.txt", content: [] }]
	match Zip.create(original, Balanced) {
		Ok(zip_bytes) => Zip.extract(zip_bytes) == Ok(original)
		Err(_) => Bool.False
	}
}

# Real-world interop: a deflate-compressed archive created by Info-ZIP's
# `zip -9` extracts to the original text
expect {
	fixture = infozip_deflate_fixture
	original = [84, 104, 101, 32, 113, 117, 105, 99, 107, 32, 98, 114, 111, 119, 110, 32, 102, 111, 120, 32, 106, 117, 109, 112, 115, 32, 111, 118, 101, 114, 32, 116, 104, 101, 32, 108, 97, 122, 121, 32, 100, 111, 103, 46, 32, 84, 104, 101, 32, 113, 117, 105, 99, 107, 32, 98, 114, 111, 119, 110, 32, 102, 111, 120, 32, 106, 117, 109, 112, 115, 32, 111, 118, 101, 114, 32, 116, 104, 101, 32, 108, 97, 122, 121, 32, 100, 111, 103, 32, 97, 103, 97, 105, 110, 32, 97, 110, 100, 32, 97, 103, 97, 105, 110, 32, 97, 110, 100, 32, 97, 103, 97, 105, 110, 46, 32, 67, 111, 109, 112, 114, 101, 115, 115, 105, 111, 110, 32, 119, 111, 114, 107, 115, 32, 98, 101, 115, 116, 32, 119, 104, 101, 110, 32, 116, 101, 120, 116, 32, 114, 101, 112, 101, 97, 116, 115, 32, 105, 116, 115, 101, 108, 102, 44, 32, 114, 101, 112, 101, 97, 116, 115, 32, 105, 116, 115, 101, 108, 102, 44, 32, 114, 101, 112, 101, 97, 116, 115, 32, 105, 116, 115, 101, 108, 102, 32, 105, 110, 32, 118, 97, 114, 105, 111, 117, 115, 32, 119, 97, 121, 115, 32, 97, 110, 100, 32, 118, 97, 114, 105, 111, 117, 115, 32, 112, 108, 97, 99, 101, 115, 32, 116, 104, 114, 111, 117, 103, 104, 111, 117, 116, 32, 116, 104, 101, 32, 118, 97, 114, 105, 111, 117, 115, 32, 116, 101, 120, 116, 46, 10]
	match Zip.extract(fixture) {
		Ok(entries) => entries.map(|e| e.path) == ["dyntest.txt"]
			and entries.map(|e| e.content) == [original]
		Err(_) => Bool.False
	}
}

# Entry index tests

# Every archive the tests read: the fixtures, the hand-built ones, and
# Zip.create's own output at every compression. Build the generated
# fixtures at test time so ordinary imports need no compile-time compression.
test_archives : () -> List(List(U8))
test_archives = || {
	created = [None, Fastest, Balanced, Smallest].map(|compression| Zip.create(sample_entries, compression) ?? [])
	[infozip_store_fixture, bsdtar_zip64_fixture, infozip_deflate_fixture, zip64_sentinel_archive, streamed_archive].concat(created)
}

# Distinct paths, an empty entry, bytes that do not compress, a UTF-8 name,
# and text that compresses differently at every level.
sample_entries : List(Zip.ZipEntry)
sample_entries = [
	{ path: "hello.txt", content: "Hello, World!".to_utf8() },
	{ path: "docs/readme.md", content: "# Readme".to_utf8() },
	{ path: "empty.txt", content: [] },
	{ path: "binary.bin", content: [0x00, 0xFF, 0x7F, 0x80, 0x01, 0xFE] },
	{ path: "utf8/räksmörgås.txt", content: "UTF-8 filename".to_utf8() },
	{ path: "big.txt", content: word_salad(4000) },
]

# `count` words chosen by a multiplicative hash, so the text repeats without
# being periodic.
word_salad : U64 -> List(U8)
word_salad = |count|
	List.repeat({}, count)
		.map_with_index(|_, i| (["the ", "cat ", "sat ", "on ", "a ", "mat, ", "and ", "then "].get(i.times_wrap(0x9E3779B97F4A7C15).shr_zf_wrap(61)) ?? "").to_utf8())
		.join()

# `entries` agrees with `extract` on paths, order and sizes, and the data it
# locates holds as many bytes as the entry says it stores.
expect {
	test_archives().all(
		|archive|
			match (Zip.entries(archive), Zip.extract(archive)) {
				(Ok(index), Ok(extracted)) =>
					index.map(|entry| entry.path) == extracted.map(|entry| entry.path)
						and index.map(|entry| entry.uncompressed_size) == extracted.map(|entry| entry.content.len())
						and index.all(|entry| entry.data_offset + entry.compressed_size <= archive.len())
				_ => Bool.False
			},
	)
}

# The index reports each entry's method and CRC as the central directory
# declares them.
expect {
	match Zip.entries(infozip_deflate_fixture) {
		Ok([entry]) => entry.method == Deflated and entry.crc == 0xE4C84C10 and entry.compressed_size == 133 and entry.uncompressed_size == 260
		_ => Bool.False
	}
}

# A method this package cannot inflate is still listed, as Other.
expect {
	archive = build_test_archive({ method: 12, crc: 0, filename: "x.bz2".to_utf8(), content: [1, 2, 3] })
	match Zip.entries(archive) {
		Ok([entry]) => entry.method == Other(12) and Zip.extract_entry(archive, entry, {}) == Err(CompressionNotSupported(12))
		_ => Bool.False
	}
}

# Two records with the same name make the archive ambiguous.
expect {
	record = { method: compression_method_store, crc: Crc32.checksum([1]), filename: "a".to_utf8(), data: [1], declared: 1 }
	archive = build_records_archive([record, { ..record, filename: "b".to_utf8() }, record])
	Zip.entries(archive) == Err(DuplicatePath("a")) and Zip.extract(archive) == Err(DuplicatePath("a"))
}

# Names are compared byte for byte, so names that differ only in case are
# distinct.
expect {
	record = { method: compression_method_store, crc: Crc32.checksum([1]), filename: "a".to_utf8(), data: [1], declared: 1 }
	archive = build_records_archive([record, { ..record, filename: "A".to_utf8() }])
	match Zip.entries(archive) {
		Ok(index) => index.map(|entry| entry.path) == ["a", "A"]
		Err(_) => Bool.False
	}
}

# An entry count far beyond what the archive could hold fails on the first
# record that is not there, here the end record itself, instead of reserving
# room for the claim.
expect {
	archive = Zip.create([{ path: "a", content: [1] }], None) ?? []
	# The classic end record's two entry counts sit 8 and 10 bytes in.
	eocd = archive.len() - 22
	claims_more = set_u16_le(set_u16_le(archive, eocd + 8, 0xFFFE), eocd + 10, 0xFFFE)
	Zip.entries(claims_more) == Err(InvalidSignature)
}

# The end of central directory record is found behind a maximal comment, and
# not further back.
expect {
	archive = Zip.create([{ path: "a", content: [1] }], None) ?? []
	eocd = archive.len() - 22
	with_comment = set_u16_le(archive, eocd + 20, 65535).concat(List.repeat(0x20, 65535))
	match Zip.entries(with_comment) {
		Ok(index) => index.map(|entry| entry.path) == ["a"]
		Err(_) => Bool.False
	}
}

# A path whose last bytes look like a ZIP64 end of central directory locator
# sits where a real one would. It is part of the last central record, so the
# archive still reads.
expect {
	path = "a".to_utf8().concat([0x50, 0x4B, 0x06, 0x07]).concat(List.repeat(0x69, 8)).concat(List.repeat(0x12, 8))
	entries = [{ path: Str.from_utf8(path) ?? "", content: [1, 2, 3] }]
	match Zip.create(entries, None) {
		Ok(archive) => Zip.extract(archive) == Ok(entries)
		Err(_) => Bool.False
	}
}

# Exactly 65535 entries fills the classic count without needing ZIP64, so a
# count of 0xFFFF with no locator is read as it is.
expect {
	archive = Zip.create([{ path: "a", content: [1] }], None) ?? []
	eocd = archive.len() - 22
	# Claim 0xFFFF records; the walk then fails on the end record itself, which
	# shows the claim was taken as written rather than as a sentinel.
	claims = set_u16_le(set_u16_le(archive, eocd + 8, 0xFFFF), eocd + 10, 0xFFFF)
	Zip.entries(claims) == Err(InvalidSignature)
}

# Bounded extraction tests

# An entry that declares more than the limit fails before it is inflated.
expect {
	data = Deflate.compress(List.repeat(0, 4096), 6)
	archive = build_records_archive([{ method: compression_method_deflate, crc: 0, filename: "bomb".to_utf8(), data, declared: 1_073_741_824 }])
	match Zip.entries(archive) {
		Ok([entry]) => Zip.extract_entry(archive, entry, { max_bytes: 1_048_576 }) == Err(EntryTooLarge({ path: "bomb", declared: 1_073_741_824, max_bytes: 1_048_576 }))
		_ => Bool.False
	}
}

# A stream that runs past its declared size stops there.
expect {
	zeros = List.repeat(0, 65_536)
	archive = build_records_archive([{ method: compression_method_deflate, crc: Crc32.checksum(zeros), filename: "bomb".to_utf8(), data: Deflate.compress(zeros, 6), declared: 1024 }])
	Zip.extract(archive) == Err(SizeMismatch({ path: "bomb", declared: 1024 }))
}

# A stream that ends before its declared size is just as wrong.
expect {
	text = word_salad(100)
	archive = build_records_archive([{ method: compression_method_deflate, crc: Crc32.checksum(text), filename: "short".to_utf8(), data: Deflate.compress(text, 6), declared: text.len() + 1 }])
	Zip.extract(archive) == Err(SizeMismatch({ path: "short", declared: text.len() + 1 }))
}

# A declared size no DEFLATE stream of that length could reach is rejected
# without inflating, whatever the limit.
expect {
	data = Deflate.compress([1, 2, 3], 6)
	declared = data.len() * 1032 + 1
	archive = build_records_archive([{ method: compression_method_deflate, crc: 0, filename: "x".to_utf8(), data, declared }])
	match Zip.entries(archive) {
		Ok([entry]) => Zip.extract_entry(archive, entry, { max_bytes: U64.highest }) == Err(SizeMismatch({ path: "x", declared }))
		_ => Bool.False
	}
}

# A stored entry's sizes must agree.
expect {
	archive = build_records_archive([{ method: compression_method_store, crc: Crc32.checksum([1, 2]), filename: "x".to_utf8(), data: [1, 2], declared: 3 }])
	match Zip.entries(archive) {
		Ok([entry]) =>
			Zip.extract_entry(archive, entry, {}) == Err(SizeMismatch({ path: "x", declared: 3 }))
				and Zip.compressed(archive, entry).map_ok(|_| {}) == Err(SizeMismatch({ path: "x", declared: 3 }))
		_ => Bool.False
	}
}

# An entry exactly at its limit extracts, and a stored entry is a slice of the
# archive.
expect {
	archive = Zip.create(sample_entries, Balanced) ?? []
	match Zip.entries(archive) {
		Ok(index) =>
			index.all(
				|entry| {
					expected = sample_entries.find_first(|sample| sample.path == entry.path) ?? { path: "", content: [] }
					Zip.extract_entry(archive, entry, { max_bytes: entry.uncompressed_size }) == Ok(expected.content)
				},
			)
		Err(_) => Bool.False
	}
}

# An entry whose data lies past the end of the archive is truncated, however
# large the claimed offset.
expect {
	archive = Zip.create([{ path: "a", content: [1] }], None) ?? []
	match Zip.entries(archive) {
		Ok([entry]) =>
			Zip.extract_entry(archive, { ..entry, data_offset: U64.highest }, {}) == Err(TruncatedArchive)
				and Zip.compressed(archive, { ..entry, compressed_size: U64.highest }).map_ok(|_| {}) == Err(TruncatedArchive)
		_ => Bool.False
	}
}

# Writer tests

# The chunks of a writer followed by its last one are the archive Zip.create
# makes, at every compression, and writing twice gives the same bytes.
expect {
	[None, Fastest, Balanced, Smallest].all(
		|compression| {
			var $writer = Zip.writer({ compression: compression })
			var $chunks = []
			for entry in sample_entries {
				match Zip.add($writer, Content(entry)) {
					Ok(added) => {
						$writer = added.writer
						$chunks = $chunks.concat(added.chunk)
					}
					Err(_) => {}
				}
			}
			written = $chunks.concat(Zip.finish($writer))
			created = Zip.create(sample_entries, compression)
			created == Ok(written) and Zip.create(sample_entries, compression) == created
		},
	)
}

# Zip.create's output for the sample entries, as roc-zip 0.2.2 wrote it.
expect {
	golden = [(None, 16158, 288689382), (Fastest, 1257, 4049207964), (Balanced, 873, 2111224123), (Smallest, 839, 1037676504)]
	golden.all(
		|(compression, len, crc)|
			match Zip.create(sample_entries, compression) {
				Ok(archive) => archive.len() == len and Crc32.checksum(archive) == crc
				Err(_) => Bool.False
			},
	)
}

# No local header Zip.create writes sets general purpose bit 3, so no entry
# has a data descriptor.
expect {
	[None, Fastest, Balanced, Smallest].all(
		|compression| {
			archive = Zip.create(sample_entries, compression) ?? []
			match Zip.entries(archive) {
				Ok(index) => {
					# Each entry's local header starts where the previous
					# entry's data ends.
					var $at = 0
					var $ok = Bool.True
					for entry in index {
						flags = decode_u16_le(archive, $at + 6) ?? 0xFFFF
						$ok = $ok and flags.bitwise_and(0x0008) == 0
						$at = entry.data_offset + entry.compressed_size
					}
					$ok
				}
				Err(_) => Bool.False
			}
		},
	)
}

# A repeated path is refused by both the writer and Zip.create.
expect {
	entry = { path: "a.txt", content: [1] }
	added = Zip.add(Zip.writer({}), Content(entry)) ?? crash "the first entry is valid"
	Zip.add(added.writer, Content(entry)).is_err()
		and Zip.create([entry, { path: "b.txt", content: [] }, entry], None) == Err(DuplicatePath("a.txt"))
}

# Unix mode and time tests

# An app bundle's worth of items, out of path order on purpose: a directory
# without its slash, a program, a plain file, an empty file and a link, each
# with its own time.
app_items : List(Zip.Item)
app_items = [
	Directory({ path: "My.app", mode: Unix(0o755), modified: Zip.dos_time(1_700_000_000) }),
	File({ path: "My.app/Contents/MacOS/My", content: word_salad(500), mode: Unix(0o755), modified: Zip.dos_time(1_700_000_002) }),
	File({ path: "My.app/Contents/Info.plist", content: "<plist/>".to_utf8(), mode: Unix(0o644) }),
	Directory({ path: "My.app/Contents/Resources/" }),
	File({ path: "My.app/Contents/PkgInfo", content: [] }),
	SymbolicLink({ path: "My.app/Current", target: "Contents/MacOS/My", modified: Zip.dos_time(1_700_000_004) }),
]

# Every item reads back with its path, order, mode, time and content, at
# every compression.
expect {
	[None, Fastest, Balanced, Smallest].all(
		|compression|
			match Zip.create_items(app_items, compression) {
				Ok(archive) =>
					match (Zip.entries(archive), Zip.extract(archive)) {
						(Ok(index), Ok(extracted)) =>
							index.map(|entry| entry.path) == ["My.app/", "My.app/Contents/MacOS/My", "My.app/Contents/Info.plist", "My.app/Contents/Resources/", "My.app/Contents/PkgInfo", "My.app/Current"]
								and index.map(|entry| entry.mode) == [Unix(0o040755), Unix(0o100755), Unix(0o100644), NotRecorded, NotRecorded, Unix(0o120777)]
								and index.map(|entry| entry.modified) == [Zip.dos_time(1_700_000_000), Zip.dos_time(1_700_000_002), Zip.dos_time(0), Zip.dos_time(0), Zip.dos_time(0), Zip.dos_time(1_700_000_004)]
								and index.map(Zip.kind) == [Directory, File, File, Directory, File, SymbolicLink]
								and extracted.map(|entry| entry.content) == [[], word_salad(500), "<plist/>".to_utf8(), [], [], "Contents/MacOS/My".to_utf8()]
						_ => Bool.False
					}
				Err(_) => Bool.False
			},
	)
}

# The central header of a file with a mode: made on Unix, S_IFREG | 0755 in
# the high 16 bits of the external attributes, and its time in both headers.
expect {
	modified = { date: 0x5B6E, time: 0xB1AA }
	archive = Zip.create_items([File({ path: "x", content: [1], mode: Unix(0o755), modified })], None) ?? []
	# Local header (30) + name (1) + content (1)
	central = 32
	archive.sublist({ start: 10, len: 4 }) == [0xAA, 0xB1, 0x6E, 0x5B]
		and archive.sublist({ start: central + 4, len: 2 }) == [20, 3]
		and archive.sublist({ start: central + 12, len: 4 }) == [0xAA, 0xB1, 0x6E, 0x5B]
		and decode_u32_le(archive, central + 38) == Ok(0x81ED0000)
}

# A directory is an empty stored entry whose name ends in one slash, with the
# MS-DOS directory bit, and S_IFDIR | its permissions when it has a mode.
expect {
	archive = Zip.create_items([Directory({ path: "d", mode: Unix(0o750) }), Directory({ path: "e/" })], Balanced) ?? []
	match Zip.entries(archive) {
		Ok([d, e]) => {
			# Local header (30) + "d/" (2); then local header (30) + "e/" (2)
			central = 64
			second = central + central_header_len + 2
			d.path == "d/"
				and e.path == "e/"
				and d.method == Stored
				and d.compressed_size == 0
				and d.uncompressed_size == 0
				and decode_u32_le(archive, central + 38) == Ok(0x41E80010)
				and decode_u16_le(archive, central + 4) == Ok(0x0314)
				and decode_u32_le(archive, second + 38) == Ok(0x00000010)
				and decode_u16_le(archive, second + 4) == Ok(0x0014)
		}
		_ => Bool.False
	}
}

# Only permission bits are taken from a mode: the file type comes from the
# item, so a file given a directory's mode is still a regular file.
expect {
	archive = Zip.create_items([File({ path: "f", content: [], mode: Unix(0o040755) }), File({ path: "g", content: [], mode: Unix(0o104755) })], None) ?? []
	match Zip.entries(archive) {
		Ok(index) => index.map(|entry| entry.mode) == [Unix(0o100755), Unix(0o104755)]
		Err(_) => Bool.False
	}
}

# Items with neither a mode nor a time are the bytes Zip.create writes.
expect {
	items : List(Zip.Item)
	items = sample_entries.map(|entry| File({ path: entry.path, content: entry.content }))
	[None, Fastest, Balanced, Smallest].all(|compression| Zip.create_items(items, compression) == Zip.create(sample_entries, compression))
}

# Zip.create records no mode, and the same time as ever.
expect {
	archive = Zip.create(sample_entries, Balanced) ?? []
	match Zip.entries(archive) {
		Ok(index) => index.all(|entry| entry.mode == NotRecorded and entry.modified == { date: 0x0021, time: 0 })
		Err(_) => Bool.False
	}
}

# The same items give the same bytes, and the writer's chunks are what
# create_items returns.
expect {
	[None, Balanced].all(
		|compression| {
			var $writer = Zip.writer({ compression: compression })
			var $chunks = []
			for item in app_items {
				added = match item {
					File(file) => Zip.add($writer, File(file))
					Directory(directory) => Zip.add($writer, Directory(directory))
					SymbolicLink(link) => Zip.add($writer, SymbolicLink(link))
				}
				match added {
					Ok(next) => {
						$writer = next.writer
						$chunks = $chunks.concat(next.chunk)
					}
					Err(_) => {}
				}
			}
			created = Zip.create_items(app_items, compression)
			created == Ok($chunks.concat(Zip.finish($writer))) and Zip.create_items(app_items, compression) == created
		},
	)
}

# A directory's path is checked with its slash, so `d` and `d/` collide, and
# an empty one is still empty.
expect {
	Zip.create_items([Directory({ path: "d" }), Directory({ path: "d/" })], None) == Err(DuplicatePath("d/"))
		and Zip.create_items([File({ path: "d/", content: [] }), Directory({ path: "d" })], None) == Err(DuplicatePath("d/"))
		and Zip.create_items([Directory({ path: "" })], None) == Err(EmptyPath(""))
}

# Modes and times recorded by other tools: Info-ZIP's and bsdtar's archives
# were made on Unix.
expect {
	infozip = Zip.entries(infozip_store_fixture) ?? []
	bsdtar = Zip.entries(bsdtar_zip64_fixture) ?? []
	infozip.map(|entry| entry.mode) == [Unix(0o100644), Unix(0o040755), Unix(0o100644)]
		and infozip.map(|entry| entry.modified) == List.repeat({ date: 0x5CE7, time: 0xBDE3 }, 3)
		and bsdtar.map(|entry| entry.mode) == [Unix(0o100644)]
}

# A copied entry keeps its bytes but not its mode or time.
expect {
	archive = Zip.create_items(app_items, Balanced) ?? []
	match copy_archive(archive) {
		Ok(copy) =>
			match Zip.entries(copy) {
				Ok(index) => index.all(|entry| entry.mode == NotRecorded and entry.modified == { date: 0x0021, time: 0 })
				Err(_) => Bool.False
			}
		Err(_) => Bool.False
	}
}

# DOS times: the epoch and before it are 1980-01-01, then an ordinary time, a
# leap day whose odd second rounds down, and the last time a header holds.
expect Zip.dos_time(0) == { date: 0x0021, time: 0 }
expect Zip.dos_time(315_532_800) == { date: 0x0021, time: 0 }
expect Zip.dos_time(1_700_000_000) == dos(2023, 11, 14, 22, 13, 20)
expect Zip.dos_time(951_827_697) == dos(2000, 2, 29, 12, 34, 56)
expect Zip.dos_time(U64.highest) == dos(2107, 12, 31, 23, 59, 58)

# Symbolic link and entry kind tests

# A link's central header: made on Unix, S_IFLNK | 0777 in the high 16 bits
# of the external attributes, its time in both headers, and its target as
# its stored content.
expect {
	modified = { date: 0x5B6E, time: 0xB1AA }
	archive = Zip.create_items([SymbolicLink({ path: "l", target: "a/b", modified })], Balanced) ?? []
	# Local header (30) + name (1) + target (3)
	central = 34
	archive.sublist({ start: 8, len: 2 }) == [0, 0]
		and archive.sublist({ start: 10, len: 4 }) == [0xAA, 0xB1, 0x6E, 0x5B]
		and archive.sublist({ start: 31, len: 3 }) == "a/b".to_utf8()
		and archive.sublist({ start: central + 4, len: 2 }) == [20, 3]
		and archive.sublist({ start: central + 12, len: 4 }) == [0xAA, 0xB1, 0x6E, 0x5B]
		and decode_u32_le(archive, central + 38) == Ok(0xA1FF0000)
}

# A target long enough to compress is deflated like any content, and reads
# back whole, at every compression.
expect {
	target = Str.repeat("../", 200).concat("target")
	[None, Fastest, Balanced, Smallest].all(
		|compression|
			match Zip.create_items([SymbolicLink({ path: "deep", target })], compression) {
				Ok(archive) =>
					match Zip.entries(archive) {
						Ok([entry]) =>
							Zip.kind(entry) == SymbolicLink
								and (entry.method == Deflated) == (compression != None)
								and Zip.extract_entry(archive, entry, {}) == Ok(target.to_utf8())
						_ => Bool.False
					}
				Err(_) => Bool.False
			},
	)
}

# A link's path is checked like any other, and the writer's chunk is what
# create_items writes.
expect {
	link : Zip.Item
	link = SymbolicLink({ path: "a", target: "b" })
	added = Zip.add(Zip.writer({ compression: None }), SymbolicLink({ path: "a", target: "b" }))
	Zip.create_items([File({ path: "a", content: [] }), link], None) == Err(DuplicatePath("a"))
		and Zip.create_items([SymbolicLink({ path: "", target: "b" })], None) == Err(EmptyPath(""))
		and added.map_ok(|{ writer, chunk }| chunk.concat(Zip.finish(writer))) == Zip.create_items([link], None)
}

# An entry with the given path and mode, for kind tests.
kind_of : Str, Zip.UnixMode -> Zip.EntryKind
kind_of = |path, mode|
	Zip.kind({ path, method: Stored, crc: 0, compressed_size: 0, uncompressed_size: 0, data_offset: 0, mode, modified: { date: 0x0021, time: 0 } })

# With no mode, or a mode without type bits, the name decides.
expect kind_of("a", NotRecorded) == File
expect kind_of("a/", NotRecorded) == Directory
expect kind_of("a", Unix(0o644)) == File
expect kind_of("a/", Unix(0o755)) == Directory
expect kind_of("a", Unix(0)) == File

# Otherwise the type bits decide, whatever the permissions.
expect kind_of("a", Unix(0o100000)) == File
expect kind_of("a", Unix(0o104755)) == File
expect kind_of("a/", Unix(0o040700)) == Directory
expect kind_of("a", Unix(0o120777)) == SymbolicLink
expect kind_of("a", Unix(0o120000)) == SymbolicLink

# unzip and bsdtar both make a directory of a regular file's mode on a name
# ending in `/`.
expect kind_of("a/", Unix(0o100644)) == Directory

# Devices, FIFOs and sockets are Other.
expect kind_of("a", Unix(0o010644)) == Other
expect kind_of("a", Unix(0o020644)) == Other
expect kind_of("a", Unix(0o060644)) == Other
expect kind_of("a", Unix(0o140755)) == Other
expect kind_of("a/", Unix(0o010644)) == Other

# A directory's mode without a trailing `/` is a file to unzip and a
# directory to bsdtar, and a link's mode with one is a directory to both, so
# neither is anything a reader can rely on.
expect kind_of("a", Unix(0o040755)) == Other
expect kind_of("a/", Unix(0o120777)) == Other

# What each writer in this package records reads back as the item it was.
expect {
	created = Zip.create(sample_entries, Balanced) ?? []
	items : List(Zip.Item)
	items = [
		Directory({ path: "d" }),
		Directory({ path: "e", mode: Unix(0o700) }),
		File({ path: "e/f", content: [1] }),
		File({ path: "e/g", content: [], mode: Unix(0o4755) }),
		SymbolicLink({ path: "e/h", target: "f" }),
	]
	written = Zip.create_items(items, None) ?? []
	(Zip.entries(created) ?? []).all(|entry| Zip.kind(entry) == File)
		and (Zip.entries(written) ?? []).map(Zip.kind) == [Directory, Directory, File, File, SymbolicLink]
}

# Info-ZIP's `zip -y` records a link as S_IFLNK on Unix, with its target as
# the content.
expect {
	index = Zip.entries(infozip_link_fixture) ?? []
	index.map(|entry| entry.path) == ["dir/", "dir/a.txt", "link"]
		and index.map(Zip.kind) == [Directory, File, SymbolicLink]
		and index.map(|entry| entry.mode) == [Unix(0o040755), Unix(0o100644), Unix(0o120755)]
		and index.map(|entry| Zip.extract_entry(infozip_link_fixture, entry, {}) ?? []) == [[], "Hello\n".to_utf8(), "dir/a.txt".to_utf8()]
}

# The fixtures from Info-ZIP's `zip -0` and `zip -9` and from bsdtar hold
# files and a directory.
expect {
	[infozip_store_fixture, infozip_deflate_fixture, bsdtar_zip64_fixture].map(|fixture| (Zip.entries(fixture) ?? []).map(Zip.kind))
		== [[File, Directory, File], [File], [File]]
}

# The DOS time of a date and a time of day, for tests.
dos : U16, U16, U16, U16, U16, U16 -> Zip.DosTime
dos = |year, month, day, hour, minute, second| {
	date: (year - 1980).shl_wrap(9) + month.shl_wrap(5) + day,
	time: hour.shl_wrap(11) + minute.shl_wrap(5) + second // 2,
}

# Copying tests

# Copy every entry of an archive into a new one through `compressed` and
# `Copied`.
copy_archive : List(U8) -> Try(List(U8), [CopyFailed])
copy_archive = |archive| {
	index = Zip.entries(archive) ? |_| CopyFailed
	var $writer = Zip.writer({})
	var $out = []
	for entry in index {
		copy = Zip.compressed(archive, entry) ? |_| CopyFailed
		added = Zip.add($writer, Copied(copy)) ? |_| CopyFailed
		$writer = added.writer
		$out = $out.concat(added.chunk)
	}
	Ok($out.concat(Zip.finish($writer)))
}

# Copied entries extract to the original content, and their data bytes in the
# new archive are the source archive's, for every fixture and compression.
expect {
	test_archives().all(
		|archive|
			match (copy_archive(archive), Zip.entries(archive)) {
				(Ok(copy), Ok(source_index)) =>
					match Zip.entries(copy) {
						Ok(copy_index) =>
							Zip.extract(copy) == Zip.extract(archive)
								and copy_index.map(|entry| entry.method) == source_index.map(|entry| entry.method)
								and copy_index.map(|entry| archive_data(copy, entry)) == source_index.map(|entry| archive_data(archive, entry))
						Err(_) => Bool.False
					}
				_ => Bool.False
			},
	)
}

archive_data : List(U8), Zip.Entry -> List(U8)
archive_data = |archive, entry| archive.sublist({ start: entry.data_offset, len: entry.compressed_size })

# An entry this package cannot inflate passes through unchanged.
expect {
	archive = build_test_archive({ method: 12, crc: 0x1234, filename: "x.bz2".to_utf8(), content: [1, 2, 3] })
	match copy_archive(archive) {
		Ok(copy) =>
			match Zip.entries(copy) {
				Ok([entry]) => entry.method == Other(12) and entry.crc == 0x1234 and archive_data(copy, entry) == [1, 2, 3]
				_ => Bool.False
			}
		Err(_) => Bool.False
	}
}

# Fixtures

# A store entry whose central directory record puts both sizes in a ZIP64
# extra field.
zip64_sentinel_archive : List(U8)
zip64_sentinel_archive = {
	content = "Hi".to_utf8()
	crc = Crc32.checksum(content)
	filename = "a".to_utf8()
	local = concat_all([
		encode_u32_le(local_file_header_sig),
		encode_u16_le(version_needed_zip64),
		encode_u16_le(0), # General purpose bit flag
		encode_u16_le(compression_method_store),
		encode_u16_le(0), # Last mod time
		encode_u16_le(dos_date_1980_01_01),
		encode_u32_le(crc),
		encode_u32_le(2), # Compressed size
		encode_u32_le(2), # Uncompressed size
		encode_u16_le(1), # Filename length
		encode_u16_le(0), # Extra field length
		filename,
		content,
	])
	central = concat_all([
		encode_u32_le(central_dir_header_sig),
		encode_u16_le(version_needed_zip64),
		encode_u16_le(version_needed_zip64),
		encode_u16_le(0), # General purpose bit flag
		encode_u16_le(compression_method_store),
		encode_u16_le(0), # Last mod time
		encode_u16_le(dos_date_1980_01_01),
		encode_u32_le(crc),
		encode_u32_le(0xFFFFFFFF), # Compressed size: in ZIP64 extra field
		encode_u32_le(0xFFFFFFFF), # Uncompressed size: in ZIP64 extra field
		encode_u16_le(1), # Filename length
		encode_u16_le(20), # Extra field length
		encode_u16_le(0), # File comment length
		encode_u16_le(0), # Disk number start
		encode_u16_le(0), # Internal file attributes
		encode_u32_le(0), # External file attributes
		encode_u32_le(0), # Offset of local header
		filename,
		encode_u16_le(zip64_extra_field_id),
		encode_u16_le(16), # Data size
		encode_u64_le(2), # Uncompressed size
		encode_u64_le(2), # Compressed size
	])
	concat_all([local, central, append_end_records([], 1, central.len(), local.len())])
}

# A streamed store entry: zeros in the local header and a data descriptor
# after the content.
streamed_archive : List(U8)
streamed_archive = {
	content = "Hello, World!".to_utf8()
	crc = Crc32.checksum(content)
	filename = "hello.txt".to_utf8()
	local = concat_all([
		encode_u32_le(local_file_header_sig),
		encode_u16_le(version_needed),
		encode_u16_le(0x0008), # General purpose bit flag: bit 3 set
		encode_u16_le(compression_method_store),
		encode_u16_le(0), # Last mod time
		encode_u16_le(dos_date_1980_01_01),
		encode_u32_le(0), # CRC32: in data descriptor
		encode_u32_le(0), # Compressed size: in data descriptor
		encode_u32_le(0), # Uncompressed size: in data descriptor
		encode_u16_le(filename.len().to_u16_wrap()),
		encode_u16_le(0), # Extra field length
		filename,
		content,
		encode_u32_le(0x08074b50), # Data descriptor signature
		encode_u32_le(crc),
		encode_u32_le(content.len().to_u32_wrap()),
		encode_u32_le(content.len().to_u32_wrap()),
	])
	central = concat_all([
		encode_u32_le(central_dir_header_sig),
		encode_u16_le(version_needed),
		encode_u16_le(version_needed),
		encode_u16_le(0x0008), # General purpose bit flag: bit 3 set
		encode_u16_le(compression_method_store),
		encode_u16_le(0), # Last mod time
		encode_u16_le(dos_date_1980_01_01),
		encode_u32_le(crc),
		encode_u32_le(content.len().to_u32_wrap()),
		encode_u32_le(content.len().to_u32_wrap()),
		encode_u16_le(filename.len().to_u16_wrap()),
		encode_u16_le(0), # Extra field length
		encode_u16_le(0), # File comment length
		encode_u16_le(0), # Disk number start
		encode_u16_le(0), # Internal file attributes
		encode_u32_le(0), # External file attributes
		encode_u32_le(0), # Offset of local header
		filename,
	])
	local.concat(central).concat(append_end_records([], 1, central.len(), local.len()))
}

# A store-mode archive created by Info-ZIP's `zip -0`, with a directory entry
# and Unix timestamp/permission extra fields.
infozip_store_fixture : List(U8)
infozip_store_fixture = [80, 75, 3, 4, 10, 0, 0, 0, 0, 0, 227, 189, 231, 92, 208, 195, 74, 236, 13, 0, 0, 0, 13, 0, 0, 0, 9, 0, 28, 0, 104, 101, 108, 108, 111, 46, 116, 120, 116, 85, 84, 9, 0, 3, 218, 115, 77, 106, 218, 115, 77, 106, 117, 120, 11, 0, 1, 4, 232, 3, 0, 0, 4, 100, 0, 0, 0, 72, 101, 108, 108, 111, 44, 32, 87, 111, 114, 108, 100, 33, 80, 75, 3, 4, 10, 0, 0, 0, 0, 0, 227, 189, 231, 92, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 0, 28, 0, 100, 105, 114, 47, 85, 84, 9, 0, 3, 218, 115, 77, 106, 218, 115, 77, 106, 117, 120, 11, 0, 1, 4, 232, 3, 0, 0, 4, 100, 0, 0, 0, 80, 75, 3, 4, 10, 0, 0, 0, 0, 0, 227, 189, 231, 92, 233, 194, 201, 170, 6, 0, 0, 0, 6, 0, 0, 0, 9, 0, 28, 0, 100, 105, 114, 47, 110, 46, 116, 120, 116, 85, 84, 9, 0, 3, 218, 115, 77, 106, 218, 115, 77, 106, 117, 120, 11, 0, 1, 4, 232, 3, 0, 0, 4, 100, 0, 0, 0, 110, 101, 115, 116, 101, 100, 80, 75, 1, 2, 30, 3, 10, 0, 0, 0, 0, 0, 227, 189, 231, 92, 208, 195, 74, 236, 13, 0, 0, 0, 13, 0, 0, 0, 9, 0, 24, 0, 0, 0, 0, 0, 0, 0, 0, 0, 164, 129, 0, 0, 0, 0, 104, 101, 108, 108, 111, 46, 116, 120, 116, 85, 84, 5, 0, 3, 218, 115, 77, 106, 117, 120, 11, 0, 1, 4, 232, 3, 0, 0, 4, 100, 0, 0, 0, 80, 75, 1, 2, 30, 3, 10, 0, 0, 0, 0, 0, 227, 189, 231, 92, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 0, 24, 0, 0, 0, 0, 0, 0, 0, 16, 0, 237, 65, 80, 0, 0, 0, 100, 105, 114, 47, 85, 84, 5, 0, 3, 218, 115, 77, 106, 117, 120, 11, 0, 1, 4, 232, 3, 0, 0, 4, 100, 0, 0, 0, 80, 75, 1, 2, 30, 3, 10, 0, 0, 0, 0, 0, 227, 189, 231, 92, 233, 194, 201, 170, 6, 0, 0, 0, 6, 0, 0, 0, 9, 0, 24, 0, 0, 0, 0, 0, 0, 0, 0, 0, 164, 129, 142, 0, 0, 0, 100, 105, 114, 47, 110, 46, 116, 120, 116, 85, 84, 5, 0, 3, 218, 115, 77, 106, 117, 120, 11, 0, 1, 4, 232, 3, 0, 0, 4, 100, 0, 0, 0, 80, 75, 5, 6, 0, 0, 0, 0, 3, 0, 3, 0, 232, 0, 0, 0, 215, 0, 0, 0, 0, 0]

# A ZIP64 store-mode archive created by bsdtar, with data descriptors, a ZIP64
# end of central directory record and ZIP64 extra fields.
bsdtar_zip64_fixture : List(U8)
bsdtar_zip64_fixture = [80, 75, 3, 4, 45, 0, 8, 0, 0, 0, 227, 189, 231, 92, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9, 0, 32, 0, 104, 101, 108, 108, 111, 46, 116, 120, 116, 117, 120, 11, 0, 1, 4, 232, 3, 0, 0, 4, 100, 0, 0, 0, 85, 84, 13, 0, 7, 218, 115, 77, 106, 218, 115, 77, 106, 218, 115, 77, 106, 72, 101, 108, 108, 111, 44, 32, 87, 111, 114, 108, 100, 33, 80, 75, 7, 8, 208, 195, 74, 236, 13, 0, 0, 0, 0, 0, 0, 0, 13, 0, 0, 0, 0, 0, 0, 0, 80, 75, 1, 2, 45, 3, 45, 0, 8, 0, 0, 0, 227, 189, 231, 92, 208, 195, 74, 236, 13, 0, 0, 0, 13, 0, 0, 0, 9, 0, 24, 0, 0, 0, 0, 0, 0, 0, 0, 0, 164, 129, 0, 0, 0, 0, 104, 101, 108, 108, 111, 46, 116, 120, 116, 117, 120, 11, 0, 1, 4, 232, 3, 0, 0, 4, 100, 0, 0, 0, 85, 84, 5, 0, 1, 218, 115, 77, 106, 80, 75, 6, 6, 44, 0, 0, 0, 0, 0, 0, 0, 45, 0, 45, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 79, 0, 0, 0, 0, 0, 0, 0, 108, 0, 0, 0, 0, 0, 0, 0, 80, 75, 6, 7, 0, 0, 0, 0, 187, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 80, 75, 5, 6, 0, 0, 0, 0, 1, 0, 1, 0, 79, 0, 0, 0, 108, 0, 0, 0, 0, 0]

# A store-mode archive created by Info-ZIP's `zip -X -y -0` on macOS: a
# directory, a file, and a symbolic link to it.
infozip_link_fixture : List(U8)
infozip_link_fixture = [80, 75, 3, 4, 10, 0, 0, 0, 0, 0, 0, 88, 120, 93, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 0, 0, 0, 100, 105, 114, 47, 80, 75, 3, 4, 10, 0, 0, 0, 0, 0, 0, 88, 120, 93, 22, 53, 150, 49, 6, 0, 0, 0, 6, 0, 0, 0, 9, 0, 0, 0, 100, 105, 114, 47, 97, 46, 116, 120, 116, 72, 101, 108, 108, 111, 10, 80, 75, 3, 4, 10, 0, 0, 0, 0, 0, 0, 88, 120, 93, 208, 9, 230, 162, 9, 0, 0, 0, 9, 0, 0, 0, 4, 0, 0, 0, 108, 105, 110, 107, 100, 105, 114, 47, 97, 46, 116, 120, 116, 80, 75, 1, 2, 30, 3, 10, 0, 0, 0, 0, 0, 0, 88, 120, 93, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 16, 0, 237, 65, 0, 0, 0, 0, 100, 105, 114, 47, 80, 75, 1, 2, 30, 3, 10, 0, 0, 0, 0, 0, 0, 88, 120, 93, 22, 53, 150, 49, 6, 0, 0, 0, 6, 0, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 164, 129, 34, 0, 0, 0, 100, 105, 114, 47, 97, 46, 116, 120, 116, 80, 75, 1, 2, 30, 3, 10, 0, 0, 0, 0, 0, 0, 88, 120, 93, 208, 9, 230, 162, 9, 0, 0, 0, 9, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 237, 161, 79, 0, 0, 0, 108, 105, 110, 107, 80, 75, 5, 6, 0, 0, 0, 0, 3, 0, 3, 0, 155, 0, 0, 0, 122, 0, 0, 0, 0, 0]

# A deflate-compressed archive created by Info-ZIP's `zip -9`.
infozip_deflate_fixture : List(U8)
infozip_deflate_fixture = [80, 75, 3, 4, 20, 0, 2, 0, 8, 0, 9, 9, 232, 92, 16, 76, 200, 228, 133, 0, 0, 0, 4, 1, 0, 0, 11, 0, 28, 0, 100, 121, 110, 116, 101, 115, 116, 46, 116, 120, 116, 85, 84, 9, 0, 3, 225, 134, 77, 106, 225, 134, 77, 106, 117, 120, 11, 0, 1, 4, 232, 3, 0, 0, 4, 100, 0, 0, 0, 141, 78, 203, 21, 130, 64, 12, 188, 91, 197, 20, 224, 163, 9, 91, 160, 129, 0, 1, 86, 96, 179, 38, 89, 22, 173, 94, 228, 61, 46, 94, 244, 54, 191, 55, 51, 245, 200, 120, 228, 208, 78, 104, 84, 74, 68, 47, 27, 238, 121, 73, 6, 89, 89, 225, 187, 61, 211, 235, 137, 78, 134, 10, 245, 255, 97, 208, 64, 33, 130, 98, 247, 141, 42, 220, 100, 73, 202, 102, 65, 34, 138, 232, 100, 104, 216, 28, 101, 228, 8, 231, 205, 161, 156, 152, 220, 16, 220, 120, 238, 175, 63, 56, 246, 246, 149, 52, 72, 54, 20, 122, 218, 49, 117, 10, 105, 166, 150, 109, 191, 166, 146, 135, 81, 178, 31, 47, 79, 247, 179, 86, 93, 222, 80, 75, 1, 2, 30, 3, 20, 0, 2, 0, 8, 0, 9, 9, 232, 92, 16, 76, 200, 228, 133, 0, 0, 0, 4, 1, 0, 0, 11, 0, 24, 0, 0, 0, 0, 0, 1, 0, 0, 0, 164, 129, 0, 0, 0, 0, 100, 121, 110, 116, 101, 115, 116, 46, 116, 120, 116, 85, 84, 5, 0, 3, 225, 134, 77, 106, 117, 120, 11, 0, 1, 4, 232, 3, 0, 0, 4, 100, 0, 0, 0, 80, 75, 5, 6, 0, 0, 0, 0, 1, 0, 1, 0, 81, 0, 0, 0, 202, 0, 0, 0, 0, 0]

# Copy stored and deflated entries into the same list, with an ordinary
# chunk in between. The directory and records match an all-chunk writer.
expect {
	input = Zip.create([{ path: "a", content: [1, 2, 3] }, { path: "b", content: List.repeat(9, 1_000) }], Balanced)?
	entries = Zip.entries(input)?
	first = Zip.compressed(input, entries.get(0)?)?
	last = Zip.compressed(input, entries.get(1)?)?
	middle = Content({ path: "c", content: [4, 5, 6] })
	one = Zip.add(Zip.writer({}), Copied(first))?
	two = Zip.add(one.writer, middle)?
	three = Zip.add(two.writer, Copied(last))?
	start = Zip.add_copied_into(Zip.writer({}), first, List.with_capacity(input.len()))?
	next = Zip.add(start.writer, middle)?
	end = Zip.add_copied_into(next.writer, last, start.bytes.concat(next.chunk))?
	expected = one.chunk.concat(two.chunk).concat(three.chunk).concat(Zip.finish(three.writer))
	end.bytes.concat(Zip.finish(end.writer)) == expected
		and Zip.add_copied_into(end.writer, first, end.bytes).map_ok(|_| {}) == Err(DuplicatePath("a"))
}

## Repacking an indexed archive retains original order and write semantics.
expect {
	parts = [{ path: "keep", content: List.repeat(42.U8, 500) }, { path: "omit", content: [1] }, { path: "replace", content: [2] }, { path: "last", content: [3] }]
	original = Zip.create(parts, Balanced)?
	listed = Zip.read_directory(original)?
	first = listed.entries().get(0)?
	last = listed.entries().get(3)?
	one = Zip.add(Zip.writer({}), Copied(Zip.compressed(original, first)?))?
	two = Zip.add(one.writer, Content({ path: "replace", content: [8, 9] }))?
	three = Zip.add(two.writer, Copied(Zip.compressed(original, last)?))?
	expected = one.chunk.concat(two.chunk).concat(three.chunk).concat(Zip.finish(three.writer))
	actual = listed.repack(
		|at, entry| match (at, entry.path) {
			(1, "omit") => Remove
			(2, "replace") => Replace([8, 9])
			_ => Keep
		},
		Balanced,
	)?
	Zip.entries(original) == Ok(listed.entries()) and actual == expected and Zip.extract(actual) == Ok([{ path: "keep", content: List.repeat(42.U8, 500) }, { path: "replace", content: [8, 9] }, { path: "last", content: [3] }])
}

# Copying checks the source range before the stored size, and accepts an
# empty range exactly at the end of the source.
expect {
	archive = Zip.create([{ path: "stored", content: [1] }], None)?
	entry = Zip.entries(archive)?.first()?
	past_end = { ..entry, data_offset: archive.len() }
	overflowing = { ..entry, data_offset: U64.highest, uncompressed_size: 2 }
	empty = { ..past_end, compressed_size: 0, uncompressed_size: 0 }
	Zip.compressed(archive, past_end).map_ok(|_| {}) == Err(TruncatedArchive)
		and Zip.compressed(archive, overflowing).map_ok(|_| {}) == Err(TruncatedArchive)
		and Zip.compressed(archive, empty).is_ok()
}

# The cursor validates only the entry it writes and never renumbers records.
expect {
	good = { method: compression_method_store, crc: Crc32.checksum([1]), filename: "a".to_utf8(), data: [1], declared: 1 }
	bad = { ..good, filename: "b".to_utf8(), declared: 2 }
	archive = build_records_archive([good, bad, { ..good, filename: "c".to_utf8() }])
	directory = Zip.read_directory(archive)?
	(first, after_first) = directory.repack_cursor(None).next(|at, _| if (at == 0) Keep else crash "the cursor evaluated a future entry")?
	failed = after_first.next(|_, _| Keep).map_ok(|_| {})
	(third, after_third) = after_first.next(|at, _| if (at == 1) Remove else if (at == 2) Replace([7]) else crash "unexpected source index")?
	(central, done) = after_third.next(|_, _| crash "there are no more entries")?
	failed == Err(CannotCopy(SizeMismatch({ path: "b", declared: 2 })))
		and directory.repack(|_, _| Keep, None).map_ok(|_| {}) == failed
		and Zip.extract(first.concat(third).concat(central)) == Ok([{ path: "a", content: [1] }, { path: "c", content: [7] }])
		and done.next(|_, _| crash "the cursor is exhausted").map_ok(|_| {}) == Err(NoMore)
}

## Appending new entries in place gives the same bytes as writing chunks.
expect {
	first = { path: "first", content: List.repeat(42.U8, 2048) }
	second = { path: "second", content: [1, 2, 3] }
	initial = Zip.writer({})
	ordinary = Zip.add(initial, Content(first))?
	last = Zip.add(ordinary.writer, Content(second))?
	expected = ordinary.chunk.concat(last.chunk).concat(Zip.finish(last.writer))
	start = Zip.add_content_into(initial, first, [])?
	end = Zip.add_content_into(start.writer, second, start.bytes)?
	actual = end.bytes.concat(Zip.finish(end.writer))
	actual == expected
		and Zip.extract(actual) == Ok([first, second])
		and Zip.add_content_into(end.writer, first, end.bytes).map_ok(|_| {}) == Err(DuplicatePath("first"))
}

## Bulk repacking preserves selector positions with removals before and
## after the central-directory reservation point.
expect {
	parts = List.repeat({}, 1024).map_with_index(|_, at| { path: "entry-${at.to_str()}", content: [] })
	source = Zip.create(parts, None)?
	directory = Zip.read_directory(source)?
	[64, 256].all(
		|kept| {
			replaced_at = kept + 16
			select = |at, _| if (at < kept) Keep else if (at == replaced_at) Replace([8]) else Remove
			repacked = directory.repack(select, None)
			selected = parts.take_first(kept).append({ path: "entry-${replaced_at.to_str()}", content: [8] })
			match Zip.create(selected, None) {
				Ok(expected) => repacked == Ok(expected)
				Err(_) => False
			}
		},
	) and directory.repack(|_, _| Keep, None) == Ok(source)
}

expect {
	parts = [{ path: "A.bin", content: [1] }, { path: "é.bin", content: [2] }]
	bytes = Zip.create(parts, None)?
	{ directory, .. } = Zip.read_ascii_caseless_directory(bytes, |_, _, _, _| Ok({}))?
	conflict = Zip.create(parts.append({ path: "a.bin", content: [3] }), None)?
	case_result = match Zip.read_ascii_caseless_directory(conflict, |_, _, _, _| Ok({})) {
		Err(CaseClash({ directory: exact, at })) => at == 2 and Zip.entries(conflict) == Ok(exact.entries())
		_ => False
	}
	directory.position("a.bin") == Ok(0)
		and directory.position("é.bin") == Ok(1)
		and directory.position("É.bin") == Err(KeyNotFound)
		and Zip.entries(bytes) == Ok(directory.directory().entries())
		and directory.directory().repack(|_, _| Keep, None) == Ok(bytes)
		and Zip.read_directory(conflict).is_ok()
		and case_result
}

expect {
	parts = [{ path: "Aa", content: [1] }, { path: "B", content: [2] }, { path: "Cc", content: [3] }]
	bytes = Zip.create(parts, None)?
	case_alias = Zip.create(parts.append({ path: "aa", content: [4] }), None)?
	inspect = |length, method, compressed, uncompressed|
		if (method == Stored and compressed == 1 and uncompressed == 1) Err(length) else Ok({})
	result = Zip.read_ascii_caseless_directory(bytes, inspect)?
	clashes = match Zip.read_ascii_caseless_directory(case_alias, inspect) {
		Err(CaseClash({ at, .. })) => at == 3
		_ => False
	}
	result.validation == Err({ at: 0, issue: 2 })
		and result.directory.position("cc") == Ok(2)
		and result.directory.directory().entries().len() == 3
		and clashes
}

## Raw and string keys agree at each packed width and on both sides of the
## width boundary, including upper/lower ASCII and untouched Unicode.
expect {
	widths = List.repeat({}, 21).map_with_index(|_, at| 14 + at)
	widths.all(
		|width| {
			middle = "b".repeat(width - 4)
			path = "AÉ".concat(middle).concat("Z")
			folded = "aÉ".concat(middle).concat("z")
			changed_unicode = "aé".concat(middle).concat("z")
			changed_suffix = "aÉ".concat(middle).concat("x")
			header = [0x51, 0x52, 0x53]
			bytes = header.concat(path.to_utf8()).concat([0x41, 0xFF])
			key = CaselessKey.from_archive(path, bytes, header.len())
			d = Dict.single(key, {})
			path.count_utf8_bytes() == width
				and key == CaselessKey.from_path(path)
				and d.contains(CaselessKey.from_path(folded))
				and !d.contains(CaselessKey.from_path(changed_unicode))
				and !d.contains(CaselessKey.from_path(changed_suffix))
				and !d.contains(CaselessKey.from_path(folded.concat("b")))
		},
	)
}

## At wider packed widths, every position remains significant after folding.
expect {
	widths = List.repeat({}, 8).map_with_index(|_, at| 24 + at)
	widths.all(
		|width| {
			path = "A".repeat(width)
			header = [0x51, 0x52, 0x53]
			bytes = header.concat(path.to_utf8()).concat([0x41, 0xFF])
			index = Dict.single(CaselessKey.from_archive(path, bytes, header.len()), {})
			positions = List.repeat({}, width).map_with_index(|_, at| at)
			index.contains(CaselessKey.from_path("a".repeat(width)))
				and positions.all(|at| !index.contains(CaselessKey.from_path("a".repeat(at).concat("b").concat("a".repeat(width - at - 1)))))
		},
	)
}

## Test the packed slot sentinel, wraparound, fingerprint collisions, and
## exhausting the probe bound without consuming unrelated archive entries.
expect {
	bytes = Zip.create([{ path: "XL/media/A0000000.bin", content: [4] }], None)?
	entries = Zip.entries(bytes)?
	hash = 0x1234_5678_0000_0007.U64
	occupied = List.repeat(0.U64, 8).set(7, 0x1234_5678_0000_0001)?
	ordinal_probe(occupied, entries, "xl/MEDIA/a0000000.BIN", hash) == Found(0)
		and ordinal_probe(occupied, entries, "xl/MEDIA/b0000000.BIN", hash) == EmptyAt(0)
		and ordinal_probe(List.repeat(1.U64, 64), [], "missing", hash) == Exhausted
}

# Reference implementation for already-folded paths, reading one word at
# a time and using a scalar tail even when a wider load is possible.
ordinal_text_hash_reference : List(U8) -> U64
ordinal_text_hash_reference = |bytes| {
	length = bytes.len()
	var $even = length.bitwise_xor(0xD6E8_FEB8_6659_FD93)
	var $odd = 0xA076_1D64_78BD_642F.U64
	var $at = 0.U64
	while length - $at >= 8 {
		word = U64.from_le_bytes(bytes, $at) ?? crash "roc-zip bug: path hash word out of bounds"
		if $at % 16 == 0 {
			$even = $even.bitwise_xor(word).times_wrap(0x9E37_79B9_7F4A_7C15)
		} else {
			$odd = $odd.bitwise_xor(word).times_wrap(0x1656_67B1_9E37_79F9)
		}
		$at = $at + 8
	}
	var $tail = 0.U64
	var $shift = 0.U8
	while $at < length {
		byte = bytes.get($at) ?? crash "roc-zip bug: path hash byte out of bounds"
		$tail = $tail.bitwise_or(byte.to_u64().shl_wrap($shift))
		$shift = $shift + 8
		$at = $at + 1
	}
	finish_ordinal_text_hash($even, $odd, $tail)
}

## Match the normalized text hash across every block and tail width.
## Adjacent archive bytes never participate, even when they differ in case.
expect {
	pattern = [0x40, 'A', 'Z', 0x5B, 'a', 'z', 0xC3, 0x89, 0]
	widths = List.repeat({}, 97).map_with_index(|_, at| at)
	offsets = [0, 1, 7, 15]
	widths.all(
		|width| {
			bytes = List.repeat({}, width).map_with_index(|_, at| pattern.get(at % pattern.len()) ?? 0)
			folded = bytes.map(|byte| if (byte >= 'A' and byte <= 'Z') byte + 32 else byte)
			reference_hash = ordinal_text_hash_reference(folded)
			offsets.all(
				|at| {
					archive = List.repeat('Q', at).concat(bytes).concat([0xFF, 'Z', 0])
					ordinal_text_hash(archive, at, width) == reference_hash
				},
			)
		},
	)
}

## Opening and querying names on either side of the packed widths form
## identical hashes without constructing another normalized string.
expect {
	List.repeat({}, 38).map_with_index(|_, at| 5 + at).all(
		|width| {
			name = "AÉ".concat("Q".repeat(width - 4)).concat("Z")
			folded = caseless_key_text(name)
			bytes = [0x81, 'A', 0x00].concat(name.to_utf8()).concat(['B', 0xFF])
			expected = ordinal_hash(CaselessKey.from_path(folded))
			ordinal_hash_at(bytes, 3, width) == expected
				and ordinal_hash_at(name.to_utf8(), 0, width) == expected
		},
	)
		and ordinal_text_hash([65], 0, 1) != ordinal_text_hash([65, 0], 0, 2)
		and ordinal_text_hash([65, 0, 0, 0, 0, 0, 0, 0], 0, 8) != ordinal_text_hash([65], 0, 1)
}

# A central filename error still precedes a missing ZIP64 field or bad
# local header. A valid ordinary entry retains its metadata.
expect {
	archive = Zip.create([{ path: "é.bin", content: [1, 2, 3] }], None)?
	central = find_central_directory(archive)?
	at = central.offset
	original = read_central_record(archive, at)?
	sentinel = set_u32_le(archive, at + 20, 0xFFFF_FFFF)
	bad_local = set_u32_le(archive, 0, 0)
	bad_filename = |bytes| set_u8(bytes, at + central_header_len, 0xFF)
	Zip.entries(archive) == Ok([original.entry])
		and read_central_record(sentinel, at).map_ok(|_| {}) == Err(TruncatedArchive)
		and read_central_record(bad_local, at).map_ok(|_| {}) == Err(InvalidSignature)
		and read_central_record(bad_filename(sentinel), at).map_ok(|_| {}) == Err(InvalidFilename)
		and read_central_record(bad_filename(bad_local), at).map_ok(|_| {}) == Err(InvalidFilename)
}

## A decoded current record is visible to the index only after admission.
expect {
	parts = [{ path: "XL/media/A0000000.bin", content: [1] }, { path: "xl/media/a0000000.bin", content: [2] }]
	bytes = Zip.create(parts, None)?
	records = Zip.entries(bytes)?
	path = "XL/media/A0000000.bin"
	alias = "xl/media/a0000000.bin"
	hash = ordinal_hash_at(path.to_utf8(), 0, path.count_utf8_bytes())
	slots = admit_ordinal(List.repeat(0.U64, 8), records.take_first(1), path, 0, hash)?
	ordinal_probe(slots, records, alias, hash) == Found(0)
		and admit_ordinal(slots, records, alias, 1, hash).map_ok(|_| {}) == Err(IndexCollision({ at: 1, path: alias }))
}

# A signature can be rejected as soon as its four bytes are present.
# Valid signatures still need the full local filename and extra lengths.
expect {
	sigs = [local_file_header_sig, 0.U32]
	offsets = [0.U64, 1, 7, 32]
	lengths = List.from_iter((0..=30).iter())
	sigs.all(
		|signature| offsets.all(
			|offset| lengths.all(
				|length| {
					header = encode_u32_le(signature).concat(List.repeat(0.U8, 22)).concat(encode_u32_le(0x1234_5678))
					bytes = List.repeat(0xFE.U8, offset).concat(header.take_first(length))
					expected = if length < 4 {
						Err(TruncatedArchive)
					} else if signature != local_file_header_sig {
						Err(InvalidSignature)
					} else if length < 30 {
						Err(TruncatedArchive)
					} else {
						Ok(offset + local_header_len + 0x5678 + 0x1234)
					}
					local_data_offset(bytes, offset) == expected
				},
			),
		),
	)
}

# An offset-backed directory leaves entries and both repack paths unchanged.
expect {
	archive = Zip.create([{ path: "A.bin", content: [1] }, { path: "é.bin", content: [2] }], None)?
	inspect = |length, _, _, _| if (length == 6) Err(length) else Ok({})
	loaded = Zip.read_ascii_caseless_offset_directory(archive, inspect)?
	directory = loaded.directory.directory()
	cached = Zip.read_directory(archive)?
	select = |at, _| if (at == 1) Replace([9]) else Keep
	(first, after_first) = directory.repack_cursor(None).next(select)?
	(second, after_second) = after_first.next(select)?
	(central, done) = after_second.next(select)?
	loaded.validation == Err({ at: 1, issue: 6 })
		and loaded.directory.position("a.BIN") == Ok(0)
		and loaded.directory.position("é.BIN") == Ok(1)
		and loaded.directory.position("É.bin") == Err(KeyNotFound)
		and directory.count() == 2
		and directory.entry_at(1) == cached.entry_at(1)
		and directory.entry_at(2) == Err(OutOfBounds)
		and directory.entries() == cached.entries()
		and directory.repack(select, None) == cached.repack(select, None)
		and directory.repack(select, None) == Ok(first.concat(second).concat(central))
		and done.next(select).map_ok(|_| {}) == Err(NoMore)
}

# When a case alias is seen first, the exact reader still wins on a later
# malformed record or duplicate before returning the alias itself.
expect {
	first = { method: compression_method_store, crc: Crc32.checksum([1]), filename: "A".to_utf8(), data: [1], declared: 1 }
	alias = { ..first, filename: "a".to_utf8() }
	later = { ..first, filename: "z".to_utf8() }
	valid = build_records_archive([first, alias, later])
	exact_duplicate = build_records_archive([first, alias, first])
	location = find_central_directory(valid)?
	one = read_central_record(valid, location.offset)?
	two = read_central_record(valid, one.next)?
	invalid = set_u32_le(valid, two.next, 0)
	check = |bytes| match Zip.read_ascii_caseless_offset_directory(bytes, |_, _, _, _| Err("observer")) {
		Err(CaseClash({ directory, at })) => Case({ at, entries: directory.entries() })
		Err(CannotRead(error)) => ZipError(error)
		Ok(_) => NoClash
	}
	check(valid) == Case({ at: 1, entries: Zip.entries(valid)? })
		and check(exact_duplicate) == ZipError(DuplicatePath("A"))
		and check(invalid) == ZipError(InvalidSignature)
}

# Check every position in names ending before, on, and after a vector boundary.
expect {
	widths = List.from_iter((0.U64..=64).iter())
	widths.all(
		|width| {
			bytes = [0xFF.U8, 0xFF].concat(List.repeat('A', width)).append(0xFF)
			valid = read_filename_length(bytes, 2, width) == read_filename(bytes, 2, width).map_ok(|_| width)
			positions = List.repeat({}, width).map_with_index(|_, index| index)
			valid and positions.all(
				|index| {
					invalid = bytes.set(index + 2, 0xFF) ?? crash "roc-zip bug: test filename byte out of bounds"
					read_filename_length(invalid, 2, width) == Err(InvalidFilename)
						and read_filename_length(invalid, 2, width) == read_filename(invalid, 2, width).map_ok(|_| width)
				},
			)
		},
	)
}

# Filename diagnostics take priority over bad ZIP64 sizes or local signatures.
expect {
	bytes = Zip.create([{ path: "xl/media/é-long-archive-name.bin", content: [1] }], None)?
	location = find_central_directory(bytes)?
	bad_name = set_u8(bytes, location.offset + central_header_len + 1, 0xFF)
	bad_local = set_u32_le(bad_name, 0, 0)
	bad_extra = set_u32_le(bad_name, location.offset + 20, 0xFFFF_FFFF)
	check = |archive| match Zip.read_ascii_caseless_offset_directory(archive, |_, _, _, _| Ok({})) {
		Err(CannotRead(InvalidFilename)) => Bool.True
		_ => Bool.False
	}
	check(bad_local) and check(bad_extra)
}

# Full raw byte comparison folds ASCII letters and preserves Unicode.
expect {
	path = "XL/media/long-É-uncompressed-resource.bin"
	alias = "xl/MEDIA/long-É-uncompressed-resource.BIN"
	distinct = "xl/MEDIA/long-é-uncompressed-resource.BIN"
	make = |name| { method: compression_method_store, crc: Crc32.checksum([1]), filename: name.to_utf8(), data: [1], declared: 1 }
	observe = |_, _, _, _| Ok({})
	clash = Zip.read_ascii_caseless_offset_directory(build_records_archive([make(path), make(alias)]), observe)
	directory = Zip.read_ascii_caseless_offset_directory(build_records_archive([make(path), make(distinct)]), observe)?
	is_clash = match clash {
		Err(CaseClash({ at, .. })) => at == 1
		_ => Bool.False
	}
	is_clash and directory.directory.position(alias) == Ok(0) and directory.directory.position(distinct) == Ok(1)
}

# Both dense and sparse offset-backed selections produce the same bytes as
# the materialized directory, including across the reserve sampling point.
expect {
	parts = List.repeat({}, 1028).map_with_index(|_, at| { path: "Part-${at.to_str()}", content: [at.to_u8_wrap()] })
	source = Zip.create(parts, None)?
	eager = Zip.read_directory(source)?
	compact = Zip.read_ascii_caseless_offset_directory(source, |_, _, _, _| Ok({}))?
	directory = compact.directory.directory()
	dense = |at, _| if (at == 257) Replace([8, 9]) else if (at == 700) Remove else Keep
	sparse = |at, _| if (at == 7) Keep else if (at == 300) Replace([10]) else Remove
	directory.repack(|_, _| Keep, None) == eager.repack(|_, _| Keep, None)
		and directory.repack(dense, None) == eager.repack(dense, None)
		and directory.repack(sparse, None) == eager.repack(sparse, None)
		and directory.repack_all(None) == eager.repack_all(None)
		and directory.repack_all(None) == directory.repack(|_, _| Keep, None)
}

# Both raw and eager names produce identical fresh headers and copied bytes.
expect {
	parts = [{ path: "plain", content: [8] }, { path: "XL/media/É😀.bin", content: List.repeat(4.U8, 256) }]
	var $parity = Bool.True
	for compression in [None, Balanced] {
		source = Zip.create(parts, compression)?
		eager = Zip.read_directory(source)?
		compact = Zip.read_ascii_caseless_offset_directory(source, |_, _, _, _| Ok({}))?
		directory = compact.directory.directory()
		$parity = $parity and eager.repack_all(Fastest) == eager.repack(|_, _| Keep, Fastest)
			and directory.repack_all(Fastest) == eager.repack_all(Fastest)
	}
	$parity
}

# The all-Keep cursor returns the same entry and central chunks as the
# generic selector for offset and eager directories.
expect {
	parts = [{ path: "A.bin", content: [8] }, { path: "XL/media/É😀.bin", content: List.repeat(4.U8, 256) }]
	archive = Zip.create(parts, Balanced)?
	eager = Zip.read_directory(archive)?
	compact = Zip.read_ascii_caseless_offset_directory(archive, |_, _, _, _| Ok({}))?
	directory = compact.directory.directory()
	keep = |_, _| Keep
	(first, after_first) = directory.repack_cursor(Balanced).next(keep)?
	(second, after_second) = after_first.next(keep)?
	(central, done) = after_second.next(keep)?
	var $parity = done.next(keep).map_ok(|_| {}) == Err(NoMore)
	for input in [directory, eager] {
		(raw_first, raw_after_first) = input.repack_cursor(Balanced).next_keep()?
		(raw_second, raw_after_second) = raw_after_first.next_keep()?
		(raw_central, raw_done) = raw_after_second.next_keep()?
		$parity = $parity and raw_first == first and raw_second == second and raw_central == central
			and raw_done.next_keep().map_ok(|_| {}) == Err(NoMore)
	}
	$parity
}

# The first selected copy failure still wins over later entry failures.
expect {
	first = { method: compression_method_store, crc: Crc32.checksum([1]), filename: "a".to_utf8(), data: [1], declared: 1 }
	earlier = { ..first, filename: "b".to_utf8(), declared: 2 }
	later = { ..first, filename: "c".to_utf8(), declared: 3 }
	source = build_records_archive([first, earlier, later])
	loaded = Zip.read_ascii_caseless_offset_directory(source, |_, _, _, _| Ok({}))?
	directory = loaded.directory.directory()
	keep = |_, _| Keep
	skip = |at, _| if (at == 1) Remove else Keep
	directory.repack(keep, None) == Err(CannotCopy(SizeMismatch({ path: "b", declared: 2 })))
		and directory.repack_all(None) == directory.repack(keep, None)
		and directory.repack(skip, None) == Err(CannotCopy(SizeMismatch({ path: "c", declared: 3 })))
}

# An empty name has higher priority than a stored-size mismatch on that
# entry. An earlier mismatch still wins over a later empty name.
expect {
	first = { method: compression_method_store, crc: Crc32.checksum([1]), filename: "".to_utf8(), data: [1], declared: 2 }
	second = { ..first, filename: "b".to_utf8() }
	tests = [
		([first, second], Err(CannotWrite(EmptyPath("")))),
		([second, first], Err(CannotCopy(SizeMismatch({ path: "b", declared: 2 })))),
	]
	var $parity = Bool.True
	for test in tests {
		(parts, expected) = test
		archive = build_records_archive(parts)
		compact = Zip.read_ascii_caseless_offset_directory(archive, |_, _, _, _| Ok({}))?
		directory = compact.directory.directory()
		cursor = directory.repack_cursor(None)
		$parity = $parity and directory.repack_all(None) == expected
			and directory.repack_all(None) == directory.repack(|_, _| Keep, None)
			and cursor.next_keep().map_ok(|_| []) == expected
			and cursor.next_keep().map_ok(|_| {}) == cursor.next(|_, _| Keep).map_ok(|_| {})
	}
	$parity
}

# Reusing a short workspace across payload boundaries preserves archive bytes.
expect {
	sizes = [0.U64, 31, 32, 512, 16_384, 16_385, 1024, 63, 32, 16_384, 31]
	entries = sizes.map_with_index(|size, index| {
		content = List.repeat({}, size).map_with_index(|_, at| ((at * (index + 1)) % 17).to_u8_wrap())
		{ path: "folder/entry-${index.to_str()}", content }
	})
	[None, Fastest, Balanced, Smallest].all(|compression| {
		var $writer = match compression {
			None => Zip.writer({ compression: None })
			Fastest => Zip.writer({ compression: Fastest })
			Balanced => Zip.writer({ compression: Balanced })
			Smallest => Zip.writer({ compression: Smallest })
		}
		var $bytes = []
		for entry in entries {
			added = match Zip.add($writer, Content(entry)) {
				Ok(result) => result
				Err(_) => return False
			}
			$writer = added.writer
			$bytes = $bytes.concat(added.chunk)
		}
		Zip.create(entries, compression) == Ok($bytes.concat(Zip.finish($writer)))
	})
}
