app [target] {
	fuzz: platform "https://github.com/lukewilliamboswell/roc-fuzz/releases/download/0.8.0/BUNcJDHxCd7xLVSe3WBioyXqR6tm1MqXwzwGgtnmqK43.tar.zst",
	xlsx: "../../package/main.roc",
	zip: "https://github.com/lukewilliamboswell/roc-zip/releases/download/0.3.0-rc5/2q3JUnEiL7N5i3cCNq4keScCxg8jgnLxVPJydRnXrr5L.tar.zst",
}

import fuzz.Fuzz
import xlsx.Xlsx
import zip.Zip

## A workbook saves to the parts it opened from. Bytes that open as a
## workbook are saved as they are; any other bytes become a generated
## workbook with up to sixteen further parts, each part's content a slice of
## the bytes, written at the compression level the second byte chooses.
## Either way:
##
## - the chunks of `chunks`, concatenated, are the bytes of `to_bytes`, and
##   saving twice gives the same bytes;
## - the saved bytes open as a workbook with the same sheets;
## - the saved archive has every entry of the opened one, in order, with its
##   name, compression method, CRC, sizes and stored bytes unchanged, and its
##   content inflates to the same bytes;
## - saving the saved workbook gives the same bytes again.
##
## roc-zip, not the package, reads the archives for these checks.
##
## Allocation ratchets, which only ever move down: saving chunk by chunk
## holds at most a constant plus the largest stored part and a share of each
## part beyond what was live before, never the archive. The declared
## examples allocate no more than they did when their ceilings were set, and
## the large workbook, with twelve parts more than the small one, at most a
## copied part's share more for each of them. Raising a ceiling needs its
## cause recorded in the pull request.
##
##     roc build --fuzz fuzz/archive_roundtrip/main.roc --output=archive
##     ./archive check && ./archive run corpus --time=10
test! : List(U8) => Fuzz.Outcome
test! = |bytes| {
	example = declared_example(bytes)
	source = if (is_workbook(bytes)) bytes else generated_workbook(bytes)
	workbook = open(source) ?? crash "a generated workbook does not open"
	parts = (Zip.entries(source) ?? []).len()

	{ value: streamed, stats: chunk_stats } = Fuzz.measure!("chunks", || stream_length(workbook))
	{ value: written, stats: buffered_stats } = Fuzz.measure!("to_bytes", || save(workbook))

	if chunk_stats.allocs + chunk_stats.reallocs > allocation_ceiling(Chunks, example, parts) {
		crash "saving chunk by chunk allocated more than its ceiling"
	}
	if buffered_stats.allocs + buffered_stats.reallocs > allocation_ceiling(ToBytes, example, parts) {
		crash "to_bytes allocated more than its ceiling"
	}
	largest = largest_stored(source)
	if chunk_stats.peak_live_bytes - chunk_stats.entry_live_bytes > chunk_memory_ceiling(largest, parts) {
		crash "saving chunk by chunk held more than the largest part allows"
	}
	if buffered_stats.peak_live_bytes - buffered_stats.entry_live_bytes > chunk_memory_ceiling(largest, parts) + 2 * written.len() {
		crash "to_bytes held more than the largest part and the archive allow"
	}
	if example == Large {
		small = open(small_workbook()) ?? crash "the small workbook does not open"
		{ value: _, stats: small_stats } = Fuzz.measure!("chunks", || stream_length(small))
		if chunk_stats.allocs + chunk_stats.reallocs > small_stats.allocs + small_stats.reallocs + 12 * copied_part_allocations {
			crash "the large workbook cost more than the small one and its further parts"
		}
	}

	if streamed != written.len() or concatenated(workbook) != written {
		crash "the chunks are not the bytes of to_bytes"
	}
	if save(workbook) != written {
		crash "saving the same workbook twice disagreed"
	}
	reopened = open(written) ?? crash "a saved workbook does not open"
	if sheet_names(reopened) != sheet_names(workbook) {
		crash "a saved workbook has different sheets"
	}
	if !same_entries(source, written) {
		crash "a saved workbook does not hold the same parts"
	}
	if save(reopened) != written {
		crash "saving the saved workbook changed its bytes"
	}
	Fuzz.keep
}

# ── Adapter: every call into roc-xlsx is in this section. ────────────────

open : List(U8) -> Try(Xlsx.Workbook, Xlsx.OpenError)
open = |bytes| Xlsx.open(bytes, {})

is_workbook : List(U8) -> Bool
is_workbook = |bytes| open(bytes).is_ok()

save : Xlsx.Workbook -> List(U8)
save = |workbook| workbook.to_bytes()

# The length of the saved archive, chunk by chunk with each chunk dropped
# once counted, as a caller streaming to a file would.
stream_length : Xlsx.Workbook -> U64
stream_length = |workbook| Iter.fold(workbook.chunks(), 0, |length, chunk| length + chunk.len())

concatenated : Xlsx.Workbook -> List(U8)
concatenated = |workbook| Iter.fold(workbook.chunks(), [], List.concat)

sheet_names : Xlsx.Workbook -> List(Str)
sheet_names = |workbook| workbook.sheets().map(|sheet| sheet.name())

# ── Checks through roc-zip. ──────────────────────────────────────────────

# Every entry, in order, with the same name, method, CRC, sizes, stored
# bytes, and inflated content or inflation failure.
same_entries : List(U8), List(U8) -> Bool
same_entries = |before, after|
	match (Zip.entries(before), Zip.entries(after)) {
		(Ok(original), Ok(saved)) =>
			original.len() == saved.len()
				and List.map2(original, saved, |a, b| same_entry(before, a, after, b)).all(|same| same)
		_ => Bool.False
	}

same_entry : List(U8), Zip.Entry, List(U8), Zip.Entry -> Bool
same_entry = |before, a, after, b|
	a.path == b.path
		and a.method == b.method
		and a.crc == b.crc
		and a.compressed_size == b.compressed_size
		and a.uncompressed_size == b.uncompressed_size
		and stored(before, a) == stored(after, b)
		# Opening reads only the parts it needs, so a corrupt payload elsewhere
		# is copied as it is and fails to inflate the same way afterwards.
		and Zip.extract_entry(before, a, {}) == Zip.extract_entry(after, b, {})

stored : List(U8), Zip.Entry -> List(U8)
stored = |bytes, entry| bytes.sublist({ start: entry.data_offset, len: entry.compressed_size })

largest_stored : List(U8) -> U64
largest_stored = |bytes| (Zip.entries(bytes) ?? []).fold(0, |largest, entry| largest.max(entry.compressed_size))

# ── Allocation ceilings. ─────────────────────────────────────────────────

# Beyond what was live: a constant, the largest part's chunk beside its
# stored bytes, and the central directory and part names, which grow with
# the number of parts in lists that double as they grow. Measured: 1,388
# bytes for the small workbook's 5 parts and 5,204 for the large one's 17,
# about 320 bytes more a part.
chunk_memory_ceiling : U64, U64 -> U64
chunk_memory_ceiling = |largest, parts| 1_024 + 2 * largest + 384 * parts

# Exact ceilings for the declared examples, as allocations plus
# reallocations measured with Roc 0.1.0-RC2, roc-zip 0.3.0-rc5 and roc-fuzz
# 0.8.0, and a linear one in the number of parts for every other input.
# A copied part takes about three and a third; `to_bytes` takes a few more
# than the chunks, to grow its output.
allocation_ceiling : [Chunks, ToBytes], [Small, Large, Generated], U64 -> U64
allocation_ceiling = |region, example, parts|
	match (region, example) {
		(Chunks, Small) => 21
		(ToBytes, Small) => 25
		(Chunks, Large) => 61
		(ToBytes, Large) => 66
		(_, Generated) => 6 * (parts + 3)
	}

# The large workbook's further allocations for each of its twelve further
# parts: 40 for the chunks, 3.33 a part.
copied_part_allocations : U64
copied_part_allocations = 4

# ── Inputs. ──────────────────────────────────────────────────────────────

declared_example : List(U8) -> [Small, Large, Generated]
declared_example = |bytes|
	if bytes == small_workbook() {
		Small
	} else if bytes == large_workbook() {
		Large
	} else {
		Generated
	}

sheet_ns : Str
sheet_ns = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

office_ns : Str
office_ns = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

package_ns : Str
package_ns = "http://schemas.openxmlformats.org/package/2006/relationships"

# The parts of a one-sheet workbook.
workbook_parts : List(Zip.ZipEntry)
workbook_parts = [
	{ path: "[Content_Types].xml", content: "<Types xmlns='http://schemas.openxmlformats.org/package/2006/content-types'><Default Extension='rels' ContentType='application/vnd.openxmlformats-package.relationships+xml'/><Default Extension='xml' ContentType='application/xml'/></Types>".to_utf8() },
	{ path: "_rels/.rels", content: "<Relationships xmlns='${package_ns}'><Relationship Id='r1' Type='${office_ns}/officeDocument' Target='xl/workbook.xml'/></Relationships>".to_utf8() },
	{ path: "xl/workbook.xml", content: "<workbook xmlns='${sheet_ns}' xmlns:r='${office_ns}'><sheets><sheet name='Data' sheetId='1' r:id='r1'/></sheets></workbook>".to_utf8() },
	{ path: "xl/_rels/workbook.xml.rels", content: "<Relationships xmlns='${package_ns}'><Relationship Id='r1' Type='${office_ns}/worksheet' Target='worksheets/sheet1.xml'/></Relationships>".to_utf8() },
	{ path: "xl/worksheets/sheet1.xml", content: "<worksheet xmlns='${sheet_ns}'><sheetData><row><c t='inlineStr'><is><t>x</t></is></c></row></sheetData></worksheet>".to_utf8() },
]

# A workbook with further parts the reader does not interpret, alternately
# XML and media, each content a slice of the bytes, and every third
# repeated so that it compresses. The second byte chooses the level.
generated_workbook : List(U8) -> List(U8)
generated_workbook = |bytes| {
	count = byte_at(bytes, 0) % 17
	level = [None, Fastest, Balanced, Smallest].get(byte_at(bytes, 1) % 4) ?? Fastest
	share = if (count == 0) 0 else bytes.len() // count
	var $entries = workbook_parts
	var $index = 0.U64
	while $index < count {
		slice = bytes.sublist({ start: share * $index, len: share })
		content = if ($index % 3 == 2) List.repeat(slice, 8).join() else slice
		path = if ($index % 2 == 0) "customXml/item${$index.to_str()}.xml" else "xl/media/image${$index.to_str()}.bin"
		$entries = $entries.append({ path, content })
		$index = $index + 1
	}
	Zip.create($entries, level) ?? crash "generated_workbook: the part names are valid"
}

byte_at : List(U8), U64 -> U64
byte_at = |bytes, at| bytes.get(at).map_ok(|byte| byte.to_u64()) ?? 0

# The one-sheet workbook.
small_workbook : () -> List(U8)
small_workbook = || workbook_of(0)

# The same workbook with twelve further parts.
large_workbook : () -> List(U8)
large_workbook = || workbook_of(12)

workbook_of : U64 -> List(U8)
workbook_of = |items| {
	var $entries = workbook_parts
	var $item = 1.U64
	while $item <= items {
		$entries = $entries.append({ path: "customXml/item${$item.to_str()}.xml", content: "<item n='${$item.to_str()}'/>".to_utf8() })
		$item = $item + 1
	}
	Zip.create($entries, Fastest) ?? crash "workbook_of: the part names are valid"
}

target = Fuzz.target_with!({
	name: "archive-roundtrip",
	examples: [
		Fuzz.example({ name: "empty", revision: "1", make: || [] }),
		Fuzz.example({ name: "small-workbook", revision: "1", make: small_workbook }),
		Fuzz.example({ name: "large-workbook", revision: "1", make: large_workbook }),
	],
	generator: Fuzz.bytes,
	test!,
	show: |bytes| Str.inspect(bytes),
})
