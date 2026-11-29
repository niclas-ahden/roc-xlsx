# XLSX benchmarks

The scan modes open a workbook once and scan its first worksheet repeatedly.
They report the row count, cell count, and sum of row numbers. The iterate
mode loops over `sheet.rows()` and keeps only the running totals. The collect
mode materializes a complete worksheet in each scan and folds over it to
compute the same totals. The values mode streams rows and also sums numbers
using `Number.to_f64()` and converts Excel serial dates using `DateTime.parts()`.
It reports numeric and calendar checksums and counts out-of-range dates. The
open mode opens the same archive bytes on every iteration and reports the
number of workbooks and sheets without scanning worksheet rows.
The `first` mode takes one row per scan and drops the iterator.

From the repository root, generate a workbook and build the optimized example.

```sh
python3 examples/bench/make_fixture.py /tmp/xlsx-workload.xlsx --rows 50000
roc build --opt=speed --debug --output=/tmp/xlsx-bench examples/bench/main.roc
/tmp/xlsx-bench /tmp/xlsx-workload.xlsx iterate 5
/tmp/xlsx-bench /tmp/xlsx-workload.xlsx collect 5
```

The generator uses the Python 3 standard library and writes a deflated
worksheet with five cells per row. It includes a numeric value, a shared
string, an inline string with an XML escape, a boolean, and a formula with a
cached value. Column B is empty. The commands above each should report
250000 rows, 1250000 cells, and a row-number sum of 6250125000.

On macOS, record 1 ms stack samples into a fresh output directory. The example
is built with optimizations and debug symbols, and its local binary is signed
to allow the sampler to attach.

```sh
examples/bench/profile.sh /tmp/xlsx-iterate-profile iterate 50000 12 3
examples/bench/profile.sh /tmp/xlsx-collect-profile collect 50000 12 3
```

The last argument is the sampling duration in seconds. Increase the scan count
if the run finishes before the sampler collects enough stacks. The script
checks the expected counts after the benchmark completes. The raw stack report
is in `sample.txt`.

The `values` fixture contains an integer, a negative fractional number, and
a date at noon in each row. Use it to measure typed value consumption.

```sh
python3 examples/bench/make_fixture.py /tmp/xlsx-values.xlsx --shape values
/tmp/xlsx-bench /tmp/xlsx-values.xlsx values 5
examples/bench/profile.sh /tmp/xlsx-values-profile values 50000 40 3 values
```

With the published dependencies, consuming typed values used 1.2% more
paired CPU than row counting on the date-styled fixture and 1.4% more on
numeric-only and fractional wide fixtures. Mixed iteration stayed within
0.5%. Across five matched two-scan runs per fixture, row and cell counts
matched and the numeric and calendar checksums were stable.
The date-styled profile verified 4.2 million cells across 28 scans. XML
subtree construction accounted for 164 of 1,519 top-of-stack samples and
the floating-point parsing builtin accounted for 35.

To measure early termination on a large worksheet, use the writer benchmark
from below to create 400,000 rows, then take the first row four times.

```sh
/tmp/xlsx-write-bench 400000 /tmp/xlsx-early.xlsx
/tmp/xlsx-bench /tmp/xlsx-early.xlsx first 4
```

On this 169 MB worksheet XML, local CRC32 and ZIP overrides brought median
wall time for four first-row scans from 2.006 s to 0.537 s across four paired
trials. With the same worksheet stored uncompressed in the ZIP, time fell
from 1.964 s to 0.451 s. All trials reported four rows and 20 cells. CRC32
accounted for 2,125 of 2,283 baseline samples and 919 of 1,239 samples with
the overrides. The iterator skips parsing later rows after it stops. It
checks ZIP integrity and XML encoding before yielding the first row.
The stored fixture peaked at 324.4 MiB RSS. A control that only loaded its
archive bytes through `Path.read_bytes!` peaked at 324.3 MiB in three runs.

In five follow-up pairs on the same workbook, the slicing-by-16 CRC32 update
cut four first-row scans from 0.525 s to 0.350 s over the slicing-by-8 draft.
The stored version went from 0.435 s to 0.259 s. The tests also verified
that a checksum error or invalid UTF-8 later in the part still fails before
the first row, while XML syntax errors remain deferred until reached.
[CRC32 draft PR](https://github.com/niclas-ahden/roc-crc32/pull/1)

In a follow-up profile with slicing-by-16, 1,336 of 2,255 samples were in
CRC32, 734 in inflation, and 116 in UTF-8 validation. Taking the first row
does little XML parsing, so the profile mainly measures whole-part checks.

On the tested Apple silicon host, a local four-lane carryless CRC32
prototype reduced median wall time from 0.350 s to 0.220 s on the deflated
worksheet and from 0.258 s to 0.128 s on the stored one. The prototype
exercises Roc's hardware carryless multiplication. RC2 has a software
fallback on targets without the instruction and exposes no feature query
for choosing the algorithm, so the draft uses portable slicing-by-16.

A portable slicing-by-32 probe also improved the first-row benchmark.
Across five paired trials on the same host, the deflated case went from
0.363 s to 0.314 s and the stored case from 0.265 s to 0.216 s. The wide
full scan and tiny control stayed within run variation. The probe uses
32 KiB of lookup tables, twice the draft's table footprint.
A 24 KiB variant reduced median time from 0.380 s to 0.336 s for the
deflated case and from 0.279 s to 0.234 s for the stored case in a separate
five-pair run. Native x86 performance remains unverified. Optimized x86-64
builds of slicing-by-16 and slicing-by-32 matched the reference checksum
under Rosetta.

A two-state portable prototype retained the 16 KiB slicing tables and
added a 256-byte table to combine partial checksums. It reduced median CPU
time on about 1 GiB of checksum input from 0.323 s to 0.301 s. All 512
segmented checksum comparisons against Python zlib matched.

For peak resident memory, run both unprofiled modes with the same fixture and
one scan. Use `/usr/bin/time -l` on macOS or `/usr/bin/time -v` on Linux.

Collecting directly with the existing row step avoids rebuilding an iterator
for each row. Across five paired trials with the same local CRC32 and ZIP
dependency overrides on both builds, collecting a worksheet of 400,000 empty
rows twice took 1.001 s before and 0.771 s after in median user
CPU time. Peak RSS fell from 44.1 MiB to 28.3 MiB. Mixed collection CPU time
fell from 1.117 s to 1.068 s, and wide collection stayed within run variation.
In the sparse profile, `memcpy` fell from 438 of 2,275 main-thread samples
to 117 of 2,284, with identical row counts and row-number sums.

```sh
python3 examples/bench/make_fixture.py /tmp/xlsx-sparse.xlsx --shape sparse
/tmp/xlsx-bench /tmp/xlsx-sparse.xlsx collect 2
```

With the published dependencies and this generated fixture, four paired
trials reduced median sparse CPU time from 1.066 s to 0.829 s and peak RSS
from 44.2 MiB to 28.0 MiB. Mixed collection CPU time fell from 1.236 s to
1.194 s, and wide collection remained within 0.3% of its original CPU time.

## Sampling results

On Apple silicon with Roc 0.1.0-RC2, the 50,000-row fixture was a 1.5 MB ZIP
archive with 11.4 MB of worksheet XML. The initial fold profile showed time in
per-event namespace resolution and allocations for staging each element's
children. The reader now uses `XmlNs.Reader.element` to parse one selected
subtree at a time and reuse in-scope namespace bindings. Five alternating
single-scan trials of the initial and integrated readers gave these medians.

| Mode | Initial wall time | Integrated wall time | Integrated peak RSS |
| --- | ---: | ---: | ---: |
| Fold | 0.785 s | 0.676 s | 17.56 MiB |
| Collect | 0.838 s | 0.684 s | 54.00 MiB |

Repeating the commands above with four-second recordings on the integrated
reader produced 2,993 fold samples and 3,019 collect samples on the main
thread. Both runs verified 600,000 rows and 3,000,000 cells across 12 scans.
XML tokenization and ZIP CRC checking remained visible in the fold profile.
The sampler reported peak physical footprints of 16.7M for fold and 53.1M
for collect.

## Row iterator

Rows were first read with a fold, `fold_rows(workbook, sheet, init, step)`,
which could not stop early. `sheet.rows()` replaced it with an iterator over
a resumable XML walk. On Apple silicon with Roc 0.1.0-RC2, five runs of five
scans of the 50,000-row fixture gave these median user times. Peak RSS was
unchanged, at about 18 MB for iterate and 56 MB for collect. The wide
fixture's times were unchanged.

| Mode | Fold | Iterator |
| --- | ---: | ---: |
| Iterate (was fold) | 3.19 s | 3.35 s |
| Collect | 2.78 s | 2.99 s |

## Writer memory

Build the writer benchmark and measure a workbook with 50,000 data rows and
five inline-string cells per row.

```sh
roc build --opt=speed --debug --output=/tmp/xlsx-write-bench examples/bench/write.roc
/usr/bin/time -l /tmp/xlsx-write-bench 50000 /tmp/xlsx-write-workload.xlsx
```

On Apple silicon with Roc 0.1.0-RC2, five alternating runs before and after
switching to row-at-a-time rendering gave median peak RSS of 278.9 MiB and
42.2 MiB. Median wall time went from 0.89 s to 0.78 s. The XLSX output was
byte-identical across both builds.

The writer now takes typed values on any number of sheets and checks each
cell before rendering its row. Three runs of the same benchmark gave a peak
RSS of 46.4 to 47.7 MiB, the input's Value tags accounting for the rise, and
wall times of 0.50 to 0.56 s.

Pass a sheet count after the output path to measure multi-sheet creation.
The writer renders and compresses one worksheet at a time.

```sh
/usr/bin/time -l /tmp/xlsx-write-bench 25000 /tmp/xlsx-eight-sheets.xlsx 8
/usr/bin/time -l /tmp/xlsx-write-bench 5000 /tmp/xlsx-thirty-two-sheets.xlsx 32
```

Across five alternating trials, peak RSS fell from 161.3 MiB to 98.2 MiB
for eight sheets of 25,000 rows and from 111.5 MiB to 74.3 MiB for 32 sheets
of 5,000 rows. Median user CPU time stayed within 1%, and each archive was
byte-identical to the corresponding archive from the original writer.

Appending XML text runs directly reduced median CPU time from 0.151 s to
0.147 s for one 50,000-row sheet and from 0.298 s to 0.290 s for five
20,000-row sheets across five paired trials. The output archives matched
byte for byte. In the six-sheet follow-up sample with published dependencies,
the CRC32 byte loop and DEFLATE accounted for 1,002 and 673 of 2,291
main-thread samples respectively.

Writing cell-type attributes from static byte lists removed a per-cell
allocation. In five paired trials, median paired CPU time fell a further
3.7% on the one-sheet workbook and 3.4% on the five-sheet workbook, with
byte-identical output.

Creating 20,000 one-row sheets took 1.312 s of median CPU with the published
ZIP dependency and 0.524 s with the signed local ZIP changes, across five
pairs with byte-identical output. In a separate 40,000-sheet profile,
1,292 of 2,261 main-thread samples were in a copy during list reallocation.
That stack disappeared in the local follow-up. The one-sheet control was
within 1%. In the local profile, 149 of 863 main-thread samples were in
zeroing the DEFLATE match tables for individual sheets.

An isolated compressor for inputs up to 16 KiB preserved output bytes but
raised median wall time by 4–6% on large-sheet controls across six trials.
The prototype stayed local.

With the local ZIP updates, writing large worksheets directly into the
archive buffer reduced median CPU time from 0.589 s to 0.562 s and peak RSS
from 79.2 MiB to 68.4 MiB for eight sheets of 25,000 rows. These are five
paired trials with byte-identical output. Metadata and small sheets use the
original chunk path. CPU time and peak RSS stayed within 1% for 20,000
one-row sheets.

A local DEFLATE patch skips redundant hash updates for runs of one repeated
byte. With the local ZIP changes on both sides, the median wall time for a
50,000-row sheet fell from 0.141 s to 0.138 s. For two sheets of 3,200 rows
with 4,096 zero characters prefixed to the row-index text, it fell from
0.136 s to 0.115 s. Five paired trials produced byte-identical XLSX files
in both cases.

Writing each XML or Excel escape directly into the worksheet buffer reduced
paired CPU by 11.5% on dense escaped text with published dependencies.
Single-sheet, five-sheet, mixed, distinct, wide, and full-width creation
improved by 1.7–2.5%. Sparse creation improved by 4.3%, and the plain-text
control improved by 0.8%. With the staged dependency fixes, the dense-escape
fixture used 19.4% less CPU. All nine workloads produced byte-identical
archives and passed independent ZIP CRC verification.
In 12 additional single-sheet pairs, median paired peak RSS differed by
less than 0.1% with either dependency set.

Rebased onto published DEFLATE RC2 with published CRC32, the offset-one
shortcut and selective three-byte hash deferral reduced median paired writer
CPU by 6.8% for one sheet, 8.2% for five sheets, and 7.1% for 32 sheets.
Mixed, wide, and full-width workbooks used 6.5–6.8% less CPU. The sparse
control used 0.4% less. All five paired trials per workload produced
byte-identical archives, and all 359 raw stream comparisons matched and
passed independent zlib decompression. The changes are staged locally
against the published DEFLATE source.
On 32 sheets with 32,000 data rows each, the compressor accounted for
564 of 1,520 main-thread samples before the change and 458 of 1,523 after
it. CRC32 remained the largest sampled stack.

Replacing two overlapping comparisons in the DEFLATE match search with
one masked 64-bit load raised median CPU time by 3.3% when compressing the
mixed lifecycle worksheet XML across five pairs. The compiler still emitted
a bounds check and a stack reload for each candidate. The prototype matched
all 80 reference streams byte for byte and stayed local.

Another local DEFLATE experiment calculates the fixed tail-comparison offset
once per match search. Across paired trials of raw worksheet XML, median
paired CPU time fell by 1.2% for mixed, 2.6% for wide, and 1.8% for wide XML
with prefixed tags. The long-text control changed by 0.1%. All 82 dependency
tests passed, and all 236 comparison streams matched byte for byte and
decompressed correctly with zlib.

On the current local dependencies, creating eight sheets of 150,000 data
rows each gave 630 of 1,343 main-thread samples in DEFLATE compression
and 171 in byte-list concatenation. The output ZIP passed CRC verification.

Writing column letters directly into each cell reference reduced median
paired CPU time by 18.3% for 256 rows × 1,024 columns and by 17.3% for
16 rows × 16,384 columns. Appending reusable XML tags and row digits from
their existing byte lists reduced median paired CPU time by 12.8% for one
50,000-row sheet and by 10.3% for five such sheets. These isolated
measurements each used five pairs against the same local dependencies and
produced byte-identical XLSX files.

With both changes applied, median paired CPU time fell by 13.7% on the
50,000-row single-sheet workbook, 11.6% on the 50,000-row mixed workbook,
30.8% on the 1,024-column workbook, and 31.2% on the dense 16,384-column
workbook. CPU time fell by 0.4% for a sparse sheet with 64 rows and six cells
per row spanning 16,384 columns. All five pairs per workload produced
byte-identical archives, and each archive passed an independent ZIP CRC
check.

In the follow-up profile of eight sheets with 150,000 data rows each,
byte-list concatenation fell from 171 to 36 top-of-stack samples. The
DEFLATE loop took 638 of 1,169 main-thread samples. The two profiles
produced byte-identical 22,935,492-byte archives.

Packing the row number once into a 64-bit word reduced median paired CPU
time by 1.8% for a single 50,000-row sheet and by 2.2% for a mixed sheet of
the same length. Wide, full-width, and sparse controls stayed within 1.2%.
Five pairs per workload emitted byte-identical archives. The writer only
formats the row number when it emits that row's first cell.
Mixed and wide edit benchmarks stayed within 0.2% and also emitted
byte-identical archives.

Compressing the same worksheet XML at DEFLATE level 5 instead of level 6
used 10.9% less median paired CPU for the 50,000-row single sheet, 11.5%
less at 1,024 columns, 14.4% less at 16,384 columns, and 24.9% less for the
50,000-row mixed sheet. The single-sheet stream grew by 12.0%, while the
other three streams stayed within 0.2% of their level-6 sizes. The sparse
sheet showed no speedup. Each level ran five times per workload, and Python
zlib verified every raw stream against its source XML. The writer keeps
level 6.

A local compression policy reduced the balanced search depth from 35 to 24
with the other settings held fixed. Paired CPU fell by 6.1% for one sheet,
5.7% for 32 sheets, 10.1% for mixed creation, 2.5% for wide creation, 4.3%
for full-width creation, 0.5% for sparse creation, and 2.4% for mixed edits.
Whole archive sizes changed by at most 0.03% across those workloads. The
decoded member bytes, CRCs, paths, and ZIP metadata matched. This is a
local experiment with a different compression policy. The existing
roc-deflate levels have a byte-output compatibility contract.
An independent check of 33 distinct XML parts up to 12 MiB decoded every
stream back to its original bytes. Aggregate compressed size fell by 0.1%,
and one rich-text worksheet's stream grew by 5.2%. The broader corpus
exposes a size tradeoff that the writer suite did not show.

A streamed comparison covered 48 distinct XML parts and 501 MB of input.
Every tested depth decoded to the original bytes. Against depth 35, depth
24 increased total compressed size by 0.69%, depth 28 by 0.18%, and depth 32
by 0.11%. The largest per-part increases were 5.2%, 1.4%, and 0.7% in that
order. The largest increase at depth 32 was on a UTF-16 worksheet.
In six matched workbook runs per shape, depth 28 reduced paired CPU by
6.5% for one 50,000-row sheet and 2.8% for 32 sheets. Depth 32 saved 2.9%
and 0.6%, respectively. Both depths preserved decoded member data and ZIP
metadata, with archive sizes within 0.01% of the depth-35 control.

An adaptive reserve spends more of the original search budget when the
current match is short and nearby candidates are still dense. On the same
48 XML parts, aggregate compressed size fell by 0.07%, and the largest
relative increase was 0.13%, one byte in a stylesheet. Every stream
decoded exactly to its source.
In six alternating workbook pairs, the reserve reduced paired CPU by
3.2% for one 50,000-row sheet, 3.4% for 32 sheets, 1.1% for the mixed
edit lifecycle, and 0.8% for the wide edit lifecycle. The decoded member
bytes and ZIP metadata matched in all four workloads, and archive sizes
fell by up to 0.06%. The reserve changes the compressed byte stream.

Computing four skipped-position hash pairs with Roc SIMD while keeping
the hash-chain updates in order raised paired median CPU time by 8.1% for
ordinary worksheet XML, 4.7% for mixed lifecycle XML, and 3.1% for
repeated text. All five timed pairs per workload and 81 additional streams
matched byte for byte. The prototype stayed local.

Reusing the last four-byte prefix after a skip removed its second
checked load in the compiled writer. Raw deflate used 0.4–1.1% less
CPU across four fixtures. The two workbook creation controls changed
by less than 0.4%. All 82 tests, 431 stream comparisons, and independent
zlib round trips passed. The experiment stayed local.

Precomputing how to emit a DEFLATE offset code and its extra bits together
saved 2.1% paired median CPU at 1,024 columns. The other four writer shapes
stayed within 0.3%. All archives and a separate differential check across
all 32,768 distances matched byte for byte. The prototype stayed local.

Deferring skipped three-byte hash updates while the minimum match is five
bytes or more saved median paired compression CPU at level 6. Ordinary XML
used 7.0% less CPU, mixed lifecycle XML 4.6% less, long text 10.1% less,
repeated text 3.4% less, and a low-alphabet control 15.9% less. Every timed
stream matched byte for byte. A separate check compared 111 streams and
observed six replays of the deferred updates, including one across three
32 KiB window slides.

With that local DEFLATE patch in the complete XLSX writer, median paired
CPU time fell by 4.8% for a single 50,000-row sheet, 1.6% for five such
sheets, 4.5% on mixed data, 4.2% at 1,024 columns, and 4.6% at 16,384
columns. Sparse creation improved by 0.6%. All five pairs per workload
produced byte-identical archives and passed an independent ZIP CRC check.
In a follow-up profile of eight sheets with 150,000 data rows each,
DEFLATE remained the largest stack at 585 of 1,046 main-thread samples.
The control took 613 of 1,125 samples in DEFLATE. The sampled workbooks
also matched byte for byte. The hottest instructions were the loop counter
and branch in the remaining four-byte hash-chain insertion loop.

In that loop, loading four overlapping prefixes at once increased median
paired compression CPU by 1.8–8.5%. Loading two increased it by 2.1–13.2%,
and carrying an unmasked relative chain index increased it by 5.0–27.1%.
Each trial used five pairs per workload and matched 111 additional streams
byte for byte. The raw scalar control already hoists the input pointer;
the four-position version adds bounds checks and reloads the carried hash.

Moving the scalar loop into its own function kept raw compression CPU
within 0.5% on all five workloads. In XLSX creation, five-sheet CPU rose
4.2% and the other five shapes stayed within 1.2%. The archives and 111
additional streams matched byte for byte. The prototype stayed local.

Loading a match-chain successor earlier in the candidate walk changed
paired workbook CPU by less than 0.9% and increased raw compression CPU by
0.3–0.9%. The compiler placed the successor load before the tail comparison
and after the tail load. All 383 stream comparisons were byte-identical and
passed independent zlib decompression. The experiment stayed local.

Deriving skipped hash-chain entries from an earlier period preserved the
complete matchfinder state in 480 comparisons and matched all 81 reference
streams byte for byte. It increased median paired lifecycle CPU time by
5.6% on the long repeated-text workbook and by 0.6–1.8% on the mixed, wide,
and entity-heavy controls. Each case used five pairs of two cycles and
produced byte-identical archives. The prototype stayed local.

Combining the trailing literal and following match flush when both fit in
the DEFLATE bit buffer changed median paired compression CPU by at most 0.6%
across four worksheet XML inputs. The prototype passed 83 tests and matched
157 complete streams byte for byte. Python zlib decoded each stream back to
its source. The prototype stayed local.

Computing the DEFLATE distance slot from leading zeros and a shifted bit
matched all 32,768 legal distances and all 157 complete reference streams.
The ordinary, wide, and prefixed-wide inputs stayed within 0.3% paired CPU.
Long-text compression used 1.2% more CPU. The prototype stayed local.

Deferring the three-byte hash table for entire phases that require
matches of at least five bytes reduced paired compression CPU by 2.1% for
mixed worksheet XML and 4.4% for wide XML. Prefixed-wide and long-text XML
used 0.7% and 1.8% more CPU. All 182 reference streams matched byte for byte
and passed independent zlib decoding, including 25 additional cases near
phase and window boundaries.

In the workbook writer the same change used 3.3% less paired CPU for mixed
creation, 2.6% less for distinct text, and 1.7% less for one repeated-text
sheet. Five repeated-text sheets used 3.3% more CPU. All five pairs per
workload emitted byte-identical archives. The change stayed local.

A writer profile with the current local dependencies and eight sheets of
175,000 data rows attributed 942 of 1,633 main-thread samples to DEFLATE.
The worksheet writer also spent time allocating and freeing temporary UTF-8
lists for short inline strings.

A bounded cache for encoded text repeated in the same column reduced
paired creation CPU by 2.0% on one sheet, 2.5% on five, and 4.1% on mixed
data with repeated text. It increased CPU by 6.7% with distinct text and
3.7% at full worksheet width. Five pairs per workload produced
byte-identical archives. The rolling cache stayed local.

A fixed cache admitted from matching cells near the start of the sheet
also produced byte-identical archives. It increased paired CPU by 5.7%
on one repeated-text sheet, 8.8% on five, 9.0% for distinct text, and
18.2% for wide creation. Each case ran five pairs. The fixed cache stayed
local as well.

## Worksheet editing

The edit benchmark reads the first sheet once, changes its first cell to the
number 42, and repeatedly replaces the original worksheet's rows and serializes
the edited archive. It reports the total bytes serialized and saves the last
archive.

```sh
python3 examples/bench/make_fixture.py /tmp/xlsx-workload.xlsx --rows 50000
roc build --opt=speed --debug --output=/tmp/xlsx-edit-bench examples/bench/edit.roc
/usr/bin/time -l /tmp/xlsx-edit-bench /tmp/xlsx-workload.xlsx 2 /tmp/xlsx-edited.xlsx
unzip -t /tmp/xlsx-edited.xlsx
```

For a three-second sample on macOS, sign the writer or edit binary with the
`com.apple.security.get-task-allow` entitlement from `profile.sh`, run the
benchmark in the background, and use `sample "$!" 3 1 -mayDie -file sample.txt`.
Use 400,000 rows for the writer or 10 edits of the mixed fixture to keep the
target running long enough to sample.

Writing the replacement sheet directly into the output buffer lowered median
peak RSS from 139.3 MiB to 122.0 MiB across five alternating trials of two edits.
Median CPU time stayed within 0.5%, and the archives were byte-identical.

Skipping row-number parsing when the grid has no extra row attributes
reduced median CPU time for two edits from 2.103 s to 2.003 s across five
alternating trials on the mixed fixture. The output was byte-identical.

The lifecycle benchmark opens and reads the mixed workbook, replaces the
first cell, serializes the edit, and reopens it to verify the new value on
each iteration. Use six iterations for a three-second sample.

```sh
roc build --opt=speed --debug --output=/tmp/xlsx-lifecycle-bench examples/bench/lifecycle.roc
/tmp/xlsx-lifecycle-bench /tmp/xlsx-workload.xlsx 2 /tmp/xlsx-reopened.xlsx
```

Writing retained XML attributes with one byte scan reduced median paired
CPU by 5.4% when attributes contained entities and whitespace references
and by 2.3% for ordinary styled rows, with published dependencies. Mixed,
wide, and entity-rich controls stayed within 0.4%. Every comparison used
five pairs of two complete edit cycles and emitted byte-identical archives.
The local-dependency build saved 6.2% and 3.8% on the two retained-attribute
fixtures. Its mixed control used 3.7% more CPU. A differential compared
3,375 values with the six-replacement encoder, including UTF-8 and literal
entity spellings. The one-pass encoder is applied in XLSX.

Across five alternating trials of two cycles, local overrides for the
CRC32 and ZIP copy patches reduced median wall time from 2.035 s to 1.809 s
at roughly 137 MiB peak RSS. Both builds read 100,000 rows and 500,000 cells
and produced byte-identical archives. ZIP compression and XML processing
were the largest sampled costs with both overrides applied.

Scanning once for the three cell-metadata markers with Roc's `U8x16` builtins
reduced median paired CPU by 5.0% on deflated long-text lifecycle runs and
5.3% on the stored version with identical worksheet XML. Dense escaped
text, mixed, wide, prefixed, entity-rich, and metadata-bearing controls
used 0.7–1.7% less CPU with the same local dependencies. All five pairs
per workload matched row and cell counts and produced byte-identical
archives. A follow-up 1,505-sample profile attributed 24 samples to the
new scan, down from 95 for the three substring searches. DEFLATE remained
the largest individual frame. The package passed 646 tests with these
overrides, including comparisons for SIMD boundaries, scalar tails, and
matches inside unrelated XML text.

With published dependencies the same scanner used 1.6% less paired CPU on
deflated long text and 2.0% less on stored long text. Ordinary mixed, wide,
prefixed-wide, and entity-rich controls used 0.7–1.5% less CPU. The dense
escape control stayed within 0.2%. The metadata-bearing workbook used 2.3%
more CPU in the first five pairs and 0.8% more in eight noisier repeat
pairs. Archives matched in every pair and the published-dependency package
passed 117 tests, the ZIP/XML oracle, and LibreOffice round trips. The
scanner is applied in XLSX.

A single fold to retain and format the extra attributes used 0.45% less
paired CPU on the metadata-bearing workbook. Mixed and wide controls stayed
within 0.2%. Five pairs per case produced byte-identical archives, and the
prototype passed 118 tests. It stayed local.

With the published dependencies, the direct row collector changed median
paired CPU time by −1.6% across ten mixed lifecycle pairs. Wide lifecycle CPU
time stayed within 0.2%. Both shapes produced byte-identical archives.

The same XLSX sources were also built with the published dependencies and
with local CRC32, DEFLATE, and ZIP changes. Median wall times on Apple silicon
with Roc 0.1.0-RC2 came from five alternating pairs per fixture.

| Fixture | Cycles per trial | Published | Local |
| --- | ---: | ---: | ---: |
| 50,000 rows × 5 cells | 2 | 1.726 s | 1.484 s |
| 256 rows × 1,024 cells | 2 | 1.321 s | 1.108 s |
| 3 rows and 32,768 extra ZIP parts | 1 | 2.190 s | 0.020 s |

Both builds reported identical row and cell counts and produced byte-identical
archives for every trial. All output ZIP members passed CRC verification.
The follow-up lifecycle sample with local dependencies still spends time
compressing, inflating, and parsing worksheet XML.

Skipping text and CDATA value construction during edit-range collection
saved less than 1% median paired wall time on mixed, wide, and entity-heavy
fixtures. The entity-heavy fixture saved 1.7% CPU. Across five pairs per
fixture, archives were byte-identical, and a separate parser differential
matched event ranges and diagnostics. The prototype stayed local.

## Archive repacking

The repack benchmark opens the workbook once and repeatedly calls `to_bytes()`.
The fixture below includes a 96 MiB uncompressed binary part, which makes
copying existing ZIP payloads visible in the profile.

```sh
python3 examples/bench/make_fixture.py /tmp/xlsx-repack-input.xlsx --rows 1 --opaque-mib 96
roc build --opt=speed --debug --output=/tmp/xlsx-repack-bench examples/bench/repack.roc
/usr/bin/time -l /tmp/xlsx-repack-bench /tmp/xlsx-repack-input.xlsx 120 /tmp/xlsx-repack-output.xlsx
unzip -t /tmp/xlsx-repack-output.xlsx
```

Use the same signing and sampling commands as for the edit benchmark. In
the initial three-second profile, 1,054 of 2,192 main-thread samples were in
`memcpy` while roc-zip assembled an intermediate entry buffer.

A local roc-zip prototype that appends copied entries directly into the
archive buffer reduced median wall time for 20 repacks from 0.928 s to
0.483 s across five alternating trials. Median peak RSS fell from 387 MiB
to 195 MiB. The archives were byte-identical, and the extra concatenation
copy did not appear in the follow-up profile. These results use a local
dependency override.

The copy patch and CRC32 patch also passed 235 package and dependency tests
together in a local build. The 96 MiB workbook repacked byte-identically
and passed `unzip -t`.

For a workbook with 32,768 empty additional ZIP entries, the open profile
showed repeated hashing during case-insensitive duplicate-name checks. Using
the insertion to detect duplicates cut median wall time from 0.926 s to
0.780 s for 80 opens across five alternating trials.

```sh
python3 examples/bench/make_fixture.py /tmp/xlsx-many-parts.xlsx --rows 3 --empty-parts 32768
/tmp/xlsx-bench /tmp/xlsx-many-parts.xlsx open 80
/usr/bin/time -l /tmp/xlsx-repack-bench /tmp/xlsx-many-parts.xlsx 1 /tmp/xlsx-many-parts-output.xlsx
/tmp/xlsx-repack-bench /tmp/xlsx-many-parts.xlsx 60 /dev/null chunks
/tmp/xlsx-repack-bench /tmp/xlsx-many-parts.xlsx 1000 /dev/null first
/tmp/xlsx-repack-bench /tmp/xlsx-many-parts.xlsx 1 /tmp/xlsx-many-parts-streamed.xlsx save-chunks
cmp /tmp/xlsx-many-parts-output.xlsx /tmp/xlsx-many-parts-streamed.xlsx
```

`chunks` counts bytes and chunks without writing them. `first` stops after
the first chunk of each pass. `save-chunks` writes one archive to disk
through a buffered file writer.

The published basic-cli writer has an 8 KiB host buffer. Each chunk
still calls into the host and checks the file handle. In an edited ZIP64
profile, hosted writes, open, truncate, and close accounted for about
300 of 1,511 main-thread samples. ZIP hashing and record generation
accounted for about 529.

Batching small chunks at 16 KiB used 2.0–7.1% less CPU on streamed
many-entry, long-name, and ZIP64 saves. Mixed and 96 MiB opaque-payload
saves stayed within 1%. Batching at 64 KiB used 7.8–9.3% less CPU on
repeated edited many-entry and ZIP64 saves. The mixed single save used
4.8% more CPU at that size. All saved outputs matched byte for byte and
passed independent CRC checks. The two-second edited ZIP64 profiles
showed 120 direct samples in the write syscall before batching and 54
with the 64 KiB batch. The two profiles wrote identical archives.

The repackaging example uses 16 KiB batches and passes larger chunks
through directly. Six matched release-build runs of the example used
2.6% less CPU for many entries, 4.7% less for long names, and 3.0% less
for ZIP64. The mixed and opaque-payload controls stayed within 1.3%.
Repeated edited saves with the same batch size used 4.6–7.7% less CPU
on the many-entry and ZIP64 fixtures. Every paired output matched byte
for byte and passed CRC checks. The 16 KiB edited ZIP64 profile had 61
direct write-syscall samples of 1,517, compared with 120 of 1,511 in
the per-chunk control. Repackaging a mixed workbook in place also
matched the control bytes and passed CRC checks.

To measure a partial traversal that stops after 4,096 chunks, use the
same fixture and build the prefix benchmark with the release flags.

```sh
roc build --opt=speed --output=/tmp/xlsx-repack-prefix examples/bench/repack_prefix.roc
/usr/bin/time -l /tmp/xlsx-repack-prefix /tmp/xlsx-many-parts.xlsx 20 4096
```

With published roc-zip 0.3.0-rc5, editing and saving the 32,774-entry fixture
with `xlsx-edit-bench` took 2.161 s median CPU across five paired trials.
The original sample showed 1,349 of 1,518 main-thread samples in `memcpy`
while growing the ZIP central directory. Keeping the ZIP writer in a loop
for edited `to_bytes()` calls reduced median CPU to 0.025 s (98.9%).
The follow-up profile had 88 `memcpy` samples across 1,509 main-thread
samples, with the earlier central-directory reallocation stack absent.
The mixed and wide edit controls and untouched repacks stayed within 0.6%
of baseline. Edited streaming already took 0.023 s with the published ZIP
build. Edited and untouched bulk and streamed output matched byte for byte
on both the 32,774-entry fixture and a 65,536-entry ZIP64 fixture, and all
entries passed Python's `ZipFile.testzip()` CRC check.

Resolving up to eight edits to their original ZIP positions before the bulk
write removed per-entry path folding and edit lookups for ordinary sheet
edits. Across five matched pairs, median CPU for 28 edits on the 32,774-entry
fixture fell from 0.371 s to 0.328 s, a paired reduction of 11.7%. Editing
the 65,536-entry ZIP64 fixture fell by 8.2%. Mixed and wide edits and
untouched bulk and streamed repacks stayed within 0.3%. All timed archive
outputs were byte-identical and passed the independent CRC check.
Disassembly identified the earlier per-entry uppercase scan at the location
that accounted for 195 of 1,500 main-thread samples in the control run.

Using Roc's ASCII lowercase builtin for every path increased paired CPU by
4.5% for 80 opens of the many-entry fixture. A 16-byte SIMD check that skips
the builtin on paths without uppercase ASCII reduced CPU by 1.6% on that
fixture. Its edit and other open controls changed by less than 0.6%. Both
case-folding experiments stayed local.

Adding 4 KiB of initial output capacity for edited archives with at least
1,024 entries changed paired CPU by less than 0.6% across many-entry and
ZIP64 edits, mixed and wide edits, and untouched repacks. Both large
edited archives grew by 38 bytes, and all timed archive outputs matched
byte for byte. The extra reservation stayed local.

Reusing `Zip.entries`' payload-range validation during workbook open avoids
constructing and immediately dropping a compressed slice for each entry.
Five matched pairs reduced median paired CPU by 3.2% for 90 opens of the
32,774-entry fixture and by 3.8% for 35 opens of the 65,536-entry ZIP64
fixture. Many-sheet and mixed opens and whole and streamed repacks were
within 0.4%. The shared-string open control used 0.8% more CPU. Whole repacks
matched byte for byte and passed ZIP CRC checks. The stored-size check still
rejects inconsistent sizes during open, including for unreferenced entries.
In matched 500-open runs, the copy-validation line went from 49 direct
samples to one.

Skipping part-name folding and the replacement-map lookup during extraction
from untouched archives saved 0.8% paired CPU on mixed opens. Many-entry,
many-sheet, shared-string, and wide controls changed by less than 0.3%.
Styles-heavy opens used 1.7% more CPU. The experiment stayed local.

Storing 16–23 byte normalized paths as two packed integers reduced paired
open CPU by 4.1% on the many-entry fixture and 4.6% on ZIP64. Styles-heavy
open used 2.0% more CPU. The prototype preserved path equality, original
spelling in diagnostics, and archive order. It stayed local.

Keeping the normalized string as the index key and hashing the same lengths
in fixed-width chunks reduced paired CPU by 1.9% for both many-entry and
ZIP64 opens. The mixed, many-sheet, styles-heavy, shared-string, and wide
controls stayed within 0.5%. In 12 longer pairs, bulk repack CPU changed by
0.1% and edited ZIP64 CPU increased by 0.9%. Bulk and streamed archives
matched byte for byte and passed independent ZIP CRC checks.
In matched 500-open profiles, direct hash runtime samples fell from 343
of 1,515 main-thread samples to 232 of 1,519. Reading and indexing the ZIP
directory remained the largest routine.

Extending fixed-width hashing to 24–31 byte paths changed paired CPU by
less than 0.6% across the same controls. Most paths in the 2,048-sheet
fixture were in that range, and opening it used 0.3% less CPU. The extension
stayed local.

Scanning ZIP paths through the string UTF-8 iterator avoided converting
paths to lists. Many-entry open CPU rose by 39% and many-sheet open CPU
rose by 2.6%. Output counts and path parity tests
matched. The iterator experiment stayed local.

A paired ZIP and XLSX prototype builds the workbook's normalized part
index while reading central-directory records. On a key collision it
replays the exact ZIP path check before reporting workbook errors, which
preserves the priority of duplicate paths, malformed records, and part
validation. The control used the same local ZIP, XML, CRC32, and DEFLATE
optimizations. In five alternating pairs, median paired CPU fell by
28.1% for the 32,774-entry fixture, 28.9% for the 65,536-entry ZIP64
fixture, and 4.0% for the 2,048-sheet fixture. Mixed and shared-string
opens and first-row reads changed by less than 0.8%. Styles-heavy open
used 0.2% more CPU. All reported workbook and row counts matched.
In two-second samples of the same 850-open workload, hash runtime routines
accounted for 122 direct samples out of 1,518 in the control. Neither routine
met the five-sample reporting cutoff in the prototype's 1,521 samples.
The prototype passed 659 tests and the workbook and LibreOffice oracles.
It depends on an additional roc-zip API.

Reading and folding 16–23 byte keys directly from each validated ZIP
filename saved a further 11.4% CPU on the many-entry fixture and 12.5%
on ZIP64. The 2,048-sheet fixture used 3.1% more CPU and the styles-heavy
control used 1.0% more. Other controls changed by less than 0.3%. All 661
tests passed, including equivalence between stored-path and query keys.
This version stayed local.

Extending the packed range to 31 bytes put the 2,048-sheet open within
0.3% of the fused text-key index. It retained CPU reductions of 12.0%
on many-entry opens and 12.4% on ZIP64. The other controls stayed within
0.4%, and all 663 tests passed.

Moving entry copyability checks into the fused scan, with the original
error priority preserved, separately cut paired CPU by 18.0% for
many-entry opens and by 17.6% for ZIP64. The many-sheet control used 1.5%
more CPU. Other controls stayed within 0.8%, and all 661 tests passed.

Combining the fused scan, the wider packed keys, and the copyability
checks cut paired CPU by 50.9% for 32,774 entries and 50.2% for ZIP64
against the tuned control before fusion. The 2,048-sheet fixture used
2.7% less CPU, and mixed opens used 2.1% less. First-row, shared-string,
and styles controls stayed within 0.6%. The five matched pairs produced
identical counts. All 665 tests and the workbook and LibreOffice oracles
passed. The combined ZIP and XLSX changes remain staged with dependency
overrides.
The combined profile put 612 of 1,521 direct samples in normalized index
probing and insertion, 256 in the record scan and append, and 213 in
central-record decoding. The generated code writes a 64-byte key/value slot
for each index entry.

Storing the packed key words as 64-bit fields kept the same equality and
hash inputs. Against the combined build, five pairs used another 4.0%
less CPU on many-entry opens and 2.7% less on ZIP64. The other controls
changed by less than 1%. All 665 tests and the interoperability checks
passed. The compiled index uses 48-byte slots. Probing and insertion
remain the largest routine, followed by the record scan and append.

Decoding each fixed central header with three overlapping 128-bit loads
in place of five 64-bit loads changed paired CPU by less than 0.7% across
all seven workloads. All 665 tests passed, including the fixed-header
truncation and signature cases. The wide-load variant stayed local.

Boxing the observer's first failure kept the successful scan state
smaller. It changed paired open CPU by less than 0.9% on the many-entry,
ZIP64, and many-sheet fixtures. Separately, doubling the bucket count
for the two large indexes saved 0.9% on many-entry opens and 0.03% on
ZIP64. The ZIP64 run used 1.0 MiB more peak RSS. Both variants passed
666 tests and stayed local. The larger table reduced direct index
samples from 504 to 409 in matched two-second profiles, while direct
record-scan and decode samples increased.

A SIMD scan for uppercase ASCII in validated filenames longer than
31 bytes saved 13.9% CPU on a 32,774-entry long-name fixture and 1.8%
on a second fixture with mixed lengths. It raised CPU by 4.1% on the
original many-entry fixture and 4.3% on ZIP64. All 666 tests passed.
The standalone change stayed local.

A compact ordinal index stores one word per bucket and verifies the full
ASCII-case-insensitive filename when fingerprints match. The initial
version saved 17.4% CPU on many-entry opens and 17.9% on ZIP64. The mixed
short/long-name fixture used 76 times as much CPU in three shorter pairs.
The sample attributed 275 direct samples to memory copies, and
disassembly showed repeated copy-on-write of the secondary dictionary.
The initial index passed 667 tests and stayed local.

Using the same ordinal table for all path widths removed that copy.
Against the earlier 48-byte dictionary index, the new table used 33.7%
less CPU for many-entry opens, 34.1% less for ZIP64, 23.7% less for mixed
names, and 12.9% less for long names. Each comparison ran in six balanced
orders, and the other five workloads stayed within 1%. Results matched
and all 668 tests passed. ZIP64 peak RSS fell from 25.8 MiB to 22.7 MiB.
This version used a caller-supplied ZIP builder.
In three paired open, edit, save, and reopen runs, CPU fell by 21.6%
for many entries, 22.1% for mixed names, and 11.3% for ZIP64. The
long-name lifecycle used 0.6% more CPU. Every saved archive was
byte-identical across variants and passed independent ZIP validation.

A ZIP-owned version validates ASCII-caseless path uniqueness internally.
On an alias, it replays the exact ZIP reader before handing the first
alias position to XLSX. Compared with the 48-byte index in six balanced
orders, it saved 30.9% CPU on many-entry opens, 31.8% on ZIP64, 24.0% on
mixed names, and 12.7% on long names. Other controls stayed within 1%.
All 668 tests and the workbook and LibreOffice oracles passed.
The combined scan and record append accounted for 722 of 1,521 direct
samples on many entries and 791 of 1,521 on mixed names. Central record
decoding accounted for 269 and 246, respectively. The ZIP API stays staged.

Folding the validated filename bytes directly into the text-key hash
saved a further 10.9% CPU on mixed names and 26.8% on long names.
The short-name many-entry fixture used 1.2% more CPU, and ZIP64
used 0.7% more. All 669 tests and the workbook and LibreOffice oracles
passed. The packed-key hash and the full comparison used to resolve a
fingerprint match stayed the same.

Extending the ordinal index from 16,384–65,536 entries to 128–131,072
cut open CPU by 9.1% at 128 entries, 25.9% at 2,048, 31.2% at 65,537,
and 31.1% at 131,072. The workbook-open benchmark raised its entry
limit equally for both builds. At 98,304 entries the extended range
instead used 59.7% more CPU. The table was 75% full, and a model of the
fixture's exact path hashes reached the 64-probe limit late in the
scan. The reader then had to replay with the dictionary.

A table sized to stay at most half full reduced the longest modeled
probe at 98,304 entries from 125 to 18. Compared with the extended
range above, the corrected variant used 57.9% less CPU on that
fixture and reduced peak RSS from 41.2 MiB to 37.7 MiB. It also uses the
ordinal index below 128 entries and finds the central directory once
before choosing an index. The six-entry and 127-entry fixtures used
1.4% and 9.3% less CPU, respectively. On standard controls, the
corrected variant used 3.2–4.9% less CPU with many entries, mixed
names, and long names, and 2.0% more on ZIP64. All 669 tests passed.

Keeping the ZIP64 extra-field decoder off the ordinary record path
separately reduced CPU by 7.1% on many entries, 7.6% on ZIP64, 5.9%
on mixed names, and 3.9% on long names. The six balanced orders used
the same sealed ordinal baseline, and all 670 tests passed. Forwarding
the declared filename length sped up the styles control by 2.4%.
It changed the four large-index workloads by at most 0.6%, so that
variant stayed separate.

With the decoder change and corrected table together, six balanced
runs against the original cutoff used 1.2% less CPU at six entries,
10.4% less at 127, 28.4% less at 2,048, 36.3% less at 98,304, and 33.8%
less at 131,072. The 98,304-entry run used 37.7 MiB of peak RSS against
41.2 MiB. The decoder change on top of the corrected table saved
5.7% on many entries, 5.5% on ZIP64, 6.2% on mixed names, and 4.3% on
long names. The other five controls stayed within 0.8%.

Three changes separately reduced open CPU on the many-entry and ZIP64
fixtures. The empty-bucket shortcut saved 3.7% and 3.0%. Narrowing the
private local-header result saved 5.5% and 4.3%. Appending the decoded
entry before index admission saved 4.7% and 3.1%. A record's alias
still takes priority over its observer error. All variants passed
their package tests and matched counts in four balanced orders.

Together, the three changes reduced open CPU by 10.2% for many entries,
8.1% for ZIP64, 7.8% for mixed names, and 4.6% for long names over
six balanced orders. The other five controls stayed within 1.1%, and
all 672 tests and the workbook and LibreOffice checks passed. The
record scan remained the largest routine in the follow-up sample.

Skipping a home bucket whose fingerprint already differed changed
paired open CPU by at most 0.9% across nine workloads. All 673 tests
passed, including a check that the home bucket still counts toward
the 64-probe limit. The experiment stayed local.

Completing ZIP validation in a separate loop after the first observer
issue removed validation state from the normal scan loop. In four
balanced orders it reduced open CPU by 11.4% for many entries, 10.2%
for ZIP64, 10.8% for mixed names, and 16.2% for long names. All 673
tests passed, including later malformed records and alias precedence.
The prechecked filename change saved at most 1.7% across nine controls.
Hashing folded blocks without constructing a packed key saved 1.9% on
many entries and 1.6% on ZIP64.
Six balanced orders confirmed the observer change at 11.1% on many
entries, 9.0% on ZIP64, 10.7% on mixed names, and 16.4% on long names.
The other five controls stayed within 0.8%. The selected patch uses
the observer change alone. The workbook and LibreOffice checks
passed, and the scan fell from 701 of 1,679 direct samples to 558
of 1,681 in matched profiles.

On the long-name control, filename hashing accounted for 427 of 1,681
direct samples. An overlapping word load for the remaining bytes
increased CPU by 20.7% on that fixture. Mixing the two words of each full
block into independent accumulators instead used 16.8% less CPU on long
names, 8.8% less on mixed names, 2.5% less on many entries, and 1.7%
less on ZIP64. The other five controls stayed within 0.4%. The longest
probe was 32 in a model covering seven fixture distributions, including
131,072 entries. All 673 tests passed. Narrowing the private central
decoder error and deferring path extraction stayed separate.
With the independent accumulators, the overlapping tail was faster.
Switching back to scalar tail assembly used 1.9–2.6% more CPU on the
four large-directory controls. The selected patch keeps the word load.
With an explicit 131,072-entry limit, it also used 8.5% less CPU at
98,304 entries and 7.5% less at 131,072 entries. In matched long-name
profiles, direct hash samples fell from 468 of 1,684 to 298 of 1,679.
The central-directory scan remained the largest routine at 470 samples.
The workbook and LibreOffice checks passed with the local override.

The follow-up tested a four-lane `U32x4` hash and a fixed-header slice
in six balanced orders. The SIMD hash used 4.2% more CPU on long names.
All eight other workloads stayed within 0.9%. The single-slice decoder
reduced five native bounds branches after the signature check to two.
All nine workloads stayed within 1.3%. The two variants passed 673
and 674 tests, respectively.

Processing two 16-byte blocks per hash iteration preserved the same
hashes and passed all 673 tests. The nine original controls stayed
within 1.1%. On two independent 16,384-entry archives, CPU fell by
0.3% with 32–65 byte names and rose by 1.3% with 32–255 byte names.

An offset-backed ZIP directory retains one 8-byte offset per entry and
validates the full record during open. On the long-name fixture, it used
8.5% less CPU and peak RSS fell from 31.4 to 20.1 MiB. On many entries,
CPU rose by 4.2% and peak RSS fell from 22.5 to 16.1 MiB. ZIP64 used 1.0%
more CPU and peak RSS fell from 33.3 to 22.8 MiB. Counts matched in all
nine workloads and six balanced orders.
With an explicit 131,072-entry limit, 98,304-entry opens used 1.5% less
CPU and peak RSS fell from 54.3 to 38.6 MiB. At 131,072 entries, CPU rose
by 3.7% and peak RSS fell from 53.2 to 48.2 MiB. Whole repack used 31.5%
more CPU on many entries. Streaming repack used 0.6% less CPU and saved
the same archive bytes. The many-entry open, read, edit, save, and reopen
cycle used 15.8% more CPU. All timed output archives matched byte for
byte and passed independent ZIP CRC checks. All 675 tests and the workbook
and LibreOffice checks passed. In paired many-entry profiles, direct
samples in `RocList.makeUnique` rose from 93 of 1,517 to 252 of 1,527.
The central-directory scan remained the largest sampled routine.

Storing checked filenames of at most 23 bytes inline used 4.6% less
CPU on many entries and 1.7% less on ZIP64. It used 10.1% more CPU on
the long-name control. The many-entry profile had 45 direct samples in
the original decref routine, down from 384, and 80 in string compaction.
All 673 tests passed. A separate Roc runtime
patch passed a test for ownership at the 23- and 24-byte boundary.
The compact and inline ZIP variants stay local.

A separate compact reader validated ASCII filenames directly with SIMD
and still used checked UTF-8 for other names. It used 12.7% less CPU on
many entries and 10.4% less on ZIP64. Mixed names used 7.2% more CPU and
long names used 12.8% more, with the Unicode names going through both
checks. All 678 tests passed. The many-entry sample moved UTF-8 validation
out of the leading routines.

Gating that preflight on short names and the UTF-8 flag kept a 9.1%
gain on many entries and 6.0% on ZIP64. It used 11.9% more CPU on
mixed names and 17.0% more on long names. An otherwise identical
flagged-ASCII control used 18.3% more CPU. Disassembly showed that the
fallback calls a separate helper, releases the validated string, and
returns the length through another result. The original compact decoder
passes the validated string directly to admission.

Passing the matcher and collision-name inputs explicitly removed the
per-entry closures from the unrestricted ASCII reader. It saved another
24.4% on many entries, 18.2% on ZIP64, 22.3% on mixed names, and 17.0%
on long names. The other five workloads stayed within 1.2%, and all
678 tests passed. A separate name-only lookup skipped the full entry
decode for `part_name`. That variant passed 676 tests and changed CPU
by less than 0.8% across nine workloads.

Reading compact entries one at a time in the bulk writer removed the
temporary entry list. Against the first compact reader, whole repack
used 29.2% less CPU on many entries and 27.7% less on long names. The
many-entry open, read, edit, save, and reopen cycle used 11.9% less CPU.
All 677 tests passed and every saved archive matched byte for byte and
passed independent ZIP CRC checks.

Combining the unrestricted ASCII scan, direct matcher inputs, and bulk
repack used 29.9% less CPU than the eager reader on many-entry opens,
25.6% less on ZIP64, 17.5% less on mixed names, and 8.2% less on long
Unicode names. Flagged ASCII and long ASCII used 30.2% and 24.3% less
CPU. The other five open workloads stayed within 1.4%. The many-entry
open, read, edit, save, and reopen cycle used 14.2% less CPU and peak
RSS fell from 19.4 to 16.0 MiB. Whole repack by itself used 3.7% more
CPU on many entries and 6.7% more on long names. All 680 tests passed,
and all saved archives matched byte for byte and passed ZIP CRC checks.
With a 131,072-entry limit, the 98,304-entry archive used 12.6% less CPU
and peak RSS fell from 37.7 to 32.5 MiB. At 131,072 entries, CPU fell
by 6.0% and peak RSS fell from 48.7 to 41.7 MiB.
The workbook and LibreOffice checks passed. Checked UTF-8 fell out of
the leading many-entry open routines. During whole repack, filename
conversion and validation together accounted for 162 of 1,676 direct
samples, and `memcpy` accounted for 246.
The inlined local-header writer and bulk loop accounted for 445 direct
samples, the central-header writer for 377, and central-record replay
for 220. The profiled driver opened once and performed 3,200 saves.

Unedited whole saves can reuse validated filename bytes directly. Against
the eager reader, the raw-name path used 16.5% less CPU on many entries,
16.3% less on long names, and 16.3% less on ZIP64. The saved archives
matched byte for byte and passed independent ZIP CRC checks. On the
many-entry workload, peak RSS was 35.0 MiB for the raw-name path, 29.0
MiB for the preceding compact writer, and 33.7 MiB for the eager writer.
The edited lifecycle controls stayed within 1% of the preceding compact
writer. All 682 tests passed, including raw and string-based output
parity and the order of empty-name and stored-size errors. The workbook
and LibreOffice round trips passed.
In the separate open-once, save-once comparison, CPU fell by 8.5% on
many entries, 7.9% on long names, and 10.1% on ZIP64 against the eager
reader. Peak RSS stayed within 0.05 MiB of the preceding compact writer
on all three single-save workloads.
In the repeated-save profile, filename conversion and validation accounted
for 145 direct samples in the preceding compact writer and dropped out
of the leading routines in the raw-name writer. The separate streamed
profile still recorded 42 UTF-8 validation samples.
A raw streamed cursor passed 683 tests and matched all output bytes.
Against the raw whole-save build, it used 38.8% more CPU in many-entry
chunk traversal and 117.4% more CPU in whole repack. It stays separate
from the selected raw whole-save path.

The shared writer helper introduced extra atomic archive-list retains
and releases. In matched profiles its list decref accounted for 330
direct samples in whole repack and 329 in chunk traversal. Keeping the
whole loop intact and putting raw copying inside the cursor reduced
many-entry traversal CPU by 8.9%, with whole repack within 0.6%. Streamed
files used 5.3% less CPU for many entries, 5.6% less for long names,
and 3.9% less on ZIP64. All 683 tests passed.

The stream profile also attributed 90 samples to copying the central
directory before writing its footer. Extending that buffer directly
reduced traversal CPU by 5.3% for many entries and 7.6% for long names.
The whole-save control stayed within 1%. All 683 tests passed. The
final chunk has the same bytes and may retain spare list capacity.
The first combined build cut traversal CPU by 14.1%, streamed-save CPU
by 5.3% for many entries and 8.6% for ZIP64, and ZIP64 peak RSS from
28.1 to 23.7 MiB. Whole repack used 2.1% more CPU and the mixed
first-chunk control 3.0% more. All 684 tests passed and emitted ZIP
files were byte-identical and passed CRC checks.

A second combined build retained the original bulk footer writer and
appended the streamed footer directly to the cursor's directory buffer.
Six matched trials per build reduced many-entry traversal CPU by 19.1%
and ZIP64 streamed-save CPU by 6.2% compared with the raw whole-save
build. Whole repack used 1.1% less CPU. Many-entry streamed-save CPU fell
by 1.2%, with greater timing variation than the traversal benchmark.
On the long-name fixture, traversal used 20.3% less CPU and streamed save
used 8.4% less. ZIP64 streamed peak RSS fell from 28.2 to 23.8 MiB.
The streamed footer and cursor changes use a local ZIP override. All
684 tests passed and the timed archives matched byte for byte and passed
CRC checks. The workbook and LibreOffice round trips passed. In a matched
traversal profile, direct copy samples fell from 117 of 1,669 to 40 of 1,673
main-thread samples. The cursor advance and central-record writer remained
the two largest routines, at 453 and 277 direct samples.

Moving the existing bulk central-directory estimate into the compact
cursor, at a dense first quarter, saved 3.0% CPU on full many-entry
traversal. The holdouts that stopped just after the reservation or after
12,000 chunks used 5.8% and 5.2% more CPU, respectively. The matched
release-build rerun put long-name and ZIP64 traversal and the long-name
streamed save within 1%. All 685 tests passed, including chunk parity
after an early removal. Every timed stream matched the control bytes
and passed CRC checks. The cursor grows its directory as chunks are
consumed.

A separate ZIP iterator captured the immutable directory once and kept
only the writer and entry position in the iteration state. With six
matched runs, full traversal used 44.8–49.4% more CPU for many entries,
long names, and ZIP64. Partial reads through 4,096 or more chunks used
about 40% more CPU on the many-entry fixture. All 195 ZIP tests passed.
The serialized bytes and CRC checks matched. The smaller state stayed
local.

Packing the fixed local ZIP header into four little-endian appends
used 5.1% less CPU on many-entry whole repacks in six matched release
runs. Traversal used 3.5% less CPU on the many-entry fixture, 3.3% less
on long names, and 1.8% less on ZIP64. The streamed disk saves changed
by at most 1.3%. All 685 tests passed, including exact classic and ZIP64
local headers with nonzero metadata, and timed archives matched byte
for byte and passed CRC checks. This encoding change uses a local ZIP
override.

With the published ZIP dependency, unedited whole saves now write entries
in a direct loop. Paired CPU fell by 4.1% for the 4,102-entry fixture,
3.2% for 32,774 entries, 4.9% for long names, and 4.0% for ZIP64. The
mixed control used 1.0% more CPU. All 128 tests passed and all saved
archives matched byte for byte and passed independent ZIP CRC checks.
The workbook and LibreOffice round trips passed. A follow-up sample still
showed ZIP path hashing and per-entry header construction under the direct
loop.

Unedited streaming now selects its copy iterator once. With the
published ZIP dependency, six paired release-build runs used 87.9% less
CPU for the first 4,096 chunks and 96.1% less for the first 12,000.
Writing the entire streamed archive to disk took 8.2% less CPU for
many entries, 7.6% less for long names, and 10.0% less for ZIP64.
Full traversal without writing used 3.2–4.5% more CPU on those three
fixtures. All 128 tests passed, each saved archive matched byte for byte,
and independent CRC checks and LibreOffice round trips passed. In two-second
release-build samples of the 4,096-chunk prefix, direct copy samples fell
from 1,361 of 1,518 to 179 of 1,517. Before the change, 1,354 of the copy
samples came from one list reallocation stack. Both binaries reported
214,293 bytes per prefix.

Full traversal had a different profile. Across 480 passes the two
builds emitted the same 1,888,409,280 bytes in 15,732,000 chunks. Direct
copy samples rose from 88 of 1,515 to 209 of 1,518. Three native call
sites moving the returned iterator state accounted for 133 of the
follow-up copy samples.

A record state without a completion tag and a state that carried the
remaining entries as a slice each changed full traversal by at most
1.4%. Using one callback for both edited and unedited streams recovered
4.4–6.1% on full traversal, but used 9.5 times as much CPU for 4,096
chunks and 30 times as much for 12,000 as the separate iterators.
Many-entry streamed save used 5.2% more CPU. All three passed the 128
package tests and remained local.

Capturing only the fields needed by the edited iterator, while retaining
two callbacks, used 0.9–1.3% less CPU on full traversal. The selected
implementation uses one callback and separate copy and edit steps. In
six matched release runs it used 12.7–13.8% less CPU on full traversal
and 15.6–16.1% less on the two partial traversals than the two-callback
implementation. Many-entry and long-name streamed saves used 0.9% and
2.4% more CPU in the same comparison.

Against the earlier build before the iterator split, the selected
implementation used 7.6–8.5% less CPU on full traversal across the
many-entry, long-name, and ZIP64 archives. These matched runs made
24 passes through each archive. Mixed full traversal and many-entry
whole repacks stayed within 1% of the two-callback implementation.
In the matched 480-pass profiles, direct copy samples fell from
209 of 1,518 to 112 of 1,664 after the shared callback change.

After replacing a worksheet cell, traversal used 12.1% less CPU for the
many-entry archive and 10.6% less for ZIP64. The corresponding streamed
saves used 2.4% and 4.9% more CPU. The mixed archive changed by less than
0.4% in both modes. All 128 package tests and 11 LibreOffice checks
passed. Every edited stream matched the control bytes and passed CRC
verification.

In matched two-second profiles during 140 edited ZIP64 saves, the main
thread recorded 1,669 samples in each build. Direct copy samples fell
from 179 to 93. Native instruction attribution identified the ASCII
uppercase scan before replacement lookup as the hottest location in the
current inlined stream loop. The same scan was present in the older
out-of-line step. Both emitted the same archive and passed CRC checks.

Reusing original local-record bytes would require matching the exact
header and filename the writer emits. A field audit found zero eligible
records across the many-entry, mixed, opaque-payload, long-name, and
ZIP64 fixtures. All had different general-purpose flags or timestamps.

Resolving up to eight edits when opening the chunk iterator used
12.1–12.6% less CPU on edited many-entry and ZIP64 traversal and
6.9–8.8% less on their streamed saves. Moving the edited worksheet to
the final member kept both results within 0.7%. The unedited 4,096-chunk
prefix used 9.2% more CPU with this three-mode dispatch. The separate
copy and replacement writer-call trial used 3.0–4.2% less CPU for
edited disk saves and 9.1–9.9% more for edited traversal. Both
experiments passed their package tests and matched saved archive bytes.

Keeping the positional and name-based lookup inside the existing edited
mode brought the unedited prefix overhead down to 2.2–2.8%. On the
many-entry and ZIP64 workbooks, the selected implementation used about
13% less CPU for edited traversal and 5.4–8.5% less for streamed saves.
The worksheet-last control used 1.0–1.3% less CPU. The edited first-chunk
workload used 3.1% more CPU. The tests compare exact chunk boundaries and
known length for eight edits, including leading, consecutive, and
trailing removals, and still exercise the fallback for larger edit sets.
All 129 package tests, eight integration cases, four fuzz smoke targets,
and 11 compatibility checks passed.
Relative to the two-callback build from before the edited-stream
regression, the selected implementation used 5.5% less CPU for the
many-entry streamed save and 5.1% less for ZIP64. Both outputs matched
byte for byte and passed independent CRC checks. The mixed edited
control stayed within 0.7%. In a follow-up profile of 140 ZIP64 saves,
direct samples in the stream driver fell from 334 of 1,669 to 170 of
1,511. The saved ZIP64 bytes matched the profiled control.

Storing edit positions at mutation time separately used 6.8–8.6% less
CPU for edited traversal, including the worksheet-last control. Streamed
saves used 2.4–4.0% less CPU. The first 4,096 unedited chunks used 4.6%
more CPU. This trial stayed local.

Boxing the edit plan reduced CPU by 2.0% for the first 4,096 unedited
chunks and increased edited traversal CPU by 7.0–7.5%. The boxed trial
passed all 129 package tests and stayed local.

On top of the published ZIP source directly, the four-appends local
header used 2.4–2.9% less CPU on full traversal, 3.9–4.2% less for the
two partial traversals, and 2.9% less for many-entry whole repacks.
All 244 package and dependency tests passed. Each timed save matched
byte for byte and passed CRC checks. This also uses a local ZIP override.

On that packed-header build, detecting duplicate write paths with a
single set insertion saved a further 4.6–5.4% CPU on full traversal,
6.2–6.3% on partial traversal, and 2.0–3.1% on streamed saves.
The 245 tests include duplicate-path details, invalid-path error order,
and continued use of a writer after a rejected insertion. Timed ZIP and
ZIP64 files matched byte for byte and passed CRC checks.
Direct samples in Wyhash and its feed routine fell from 285 of 1,663
to 197 of 1,669 in matched full-traversal profiles.

With the selected XLSX iterator, those two local ZIP changes together
saved 7.8–8.7% CPU on full traversal, 4.6% on the many-entry whole
repack, and 0.8–3.2% on streamed saves. This combined build also passed
all 245 tests and wrote byte-identical archives with valid CRCs.

Combining the read-side single insertion with the two writer changes on
the exact pinned ZIP release used 15.2–15.8% less CPU on large-directory
opens, 7.8–8.5% less on full traversal, and 5.7–7.0% less on streamed
saves. Mixed and shared-string opens stayed within 0.5%. Direct samples
in Wyhash and its feed routine fell from 232 of 1,522 to 128 of 1,520 in
matched 700-open profiles.

Giving the ZIP writer the validated entry count for whole repacks
saved a further 14.9–16.7% CPU on the three large-directory fixtures.
The many-entry stream, which still starts with an empty table, used
1.8% more CPU in that trial. Direct Wyhash samples fell from 121 of
1,506 to 57 of 1,507 during matched 480-repack profiles. All 246
package and dependency tests passed and archive bytes and CRCs matched.
Both variants use local ZIP overrides.

Feeding 16–23-byte writer names to the seeded hasher as two fixed-width
writes used 5.9–6.3% less CPU for traversal on the two short-name-heavy
archives. The mixed and long-name traversal controls stayed within 0.6%.
All 247 package and dependency tests passed, including exact path equality
and duplicate diagnostics across the neighboring lengths.

The complete local override combines single insertion during directory
read and write, packed local headers, fixed-width hashing for short names,
and the whole-save capacity hint. Against the stock dependency, it used
14.2–14.8% less CPU for large-directory opens, 8.5–14.1% less on full
traversal, 20.6% less on the many-entry whole repack, and 7.0–8.7% less
on streamed saves. Mixed and shared-string opens stayed within 0.8%.
All 247 tests passed, and paired
archives matched byte for byte and passed CRC checks.

Against its matched compact-and-bulk baseline, a 32-bit ordinal table
kept ordinary open CPU within 2%. At 98,304 entries it used 2.7% less CPU
and 3.0 MiB less peak RSS. At 131,072 entries CPU was flat and peak RSS
fell by 1.9 MiB. All 678 tests passed. A bulk initializer for the existing
64-bit table saved 2.5% and 5.3% on the flagged and long ASCII controls,
while the two large fixtures used 2.2% and 0.6% more CPU. All 681 tests
passed. Both changes are staged separately.
On the direct-matcher scanner, the 32-bit table saved 4.9 MiB at
98,304 entries and 3.1 MiB at 131,072 entries, with both CPU results
within 1%. Mixed-name opens used 3.6% more CPU. All 681 tests passed.

A smaller result from the compact central-directory decoder carried only
the name length, method, and sizes needed by open. All 681 tests passed,
and ten of the eleven open workloads stayed within 1.8%. Mixed names
used 8.5% more CPU, so this experiment stays separate.

Workbook creation now checks sheet-name uniqueness with one set insertion
per name. An eight-pair confirmation reduced median paired CPU by 1.4% on
20,000 one-row sheets and by 0.2% on 32 sheets of 12,500 rows. Both workloads
produced byte-identical archives that passed ZIP CRC checks. Duplicate names
are still reported before validating sheet contents.

Worksheet creation now walks rows and cells by index. With the same local
dependency overrides on each side, it used 30.3% less CPU on the sparse
fixture, 2.7% less on the narrow sheet, and 3.1% less on five sheets.
The other six shapes used 0.7–1.9% less CPU. All nine workloads produced
byte-identical archives and passed ZIP CRC checks in five alternating pairs.
With published dependencies, sparse creation used 28.2% less CPU.
Mixed, full-width, and wide creation used 1.5%, 0.7%, and 0.5% less
CPU, respectively. All four outputs matched byte for byte. All 128
worktree tests and the workbook and LibreOffice checks passed.

Packing A1 references into one or two word appends saved 2.2% CPU in
sparse creation and 1.6% in wide creation. The other seven creation
workloads and all three edit workloads stayed within 1%. All 129 tests
passed, and the timed archives matched byte for byte and passed ZIP CRC
checks. The experiment stayed local.

Skipping empty attribute dictionaries during edit rendering raised
CPU by 1.4% on the mixed edit fixture. The other three edit fixtures
stayed within 1%. The four open, edit, save, and reopen workloads stayed
within 1.1%. Both builds used published dependencies. All 128 tests
passed, and the eight timed outputs matched byte for byte and passed ZIP
CRC checks. The experiment stayed local.

Limiting recalculation XML to the spans used by metadata editing reduced
the number of retained marks from 2,050 to 2 on a 2,048-sheet workbook.
CPU stayed within 0.6% on all five edit fixtures. Every timed archive
matched byte for byte and passed ZIP CRC checks. All 129 tests passed,
including matching errors for malformed descendants beyond the retained
depth. The experiment stayed local.

The worksheet edit parser can skip expanding attributes and handing off
start and end events below the row depth. It still validates the entire
document and resolves qualified attributes and namespace declarations.
Against the staged parser baseline, this used 18.3% less edit CPU on the
wide sheet, 14.1% less on mixed, 10.4% less with escaped row attributes,
and 7.3% less with retained cell attributes. The many-sheet control used
1.1% less. All five saved archives matched byte for byte and passed ZIP
CRC checks. All 485 tests passed, including 260 parser comparisons.
The full edit cycle used 15.5% less CPU on mixed, 11.3% less on wide,
8.1% less with retained cells, and 7.1% less with escaped row attributes.
The many-sheet cycle stayed within 0.3%. All five cycle outputs matched
byte for byte and passed ZIP CRC checks. Reader-only worksheet iterations
stayed within 0.7%. Rich and prefixed shared-string opens used 1.4% and
1.6% more CPU, respectively, with matching reader counts. The workbook
and LibreOffice round trips passed.
Specializing event delivery kept all seven reader workloads within 0.6%
of the original default fold. Rich and prefixed shared-string opens
changed by 0.5% and 0.1%, respectively. In the same three-arm comparison,
edit CPU fell by 18.3% on wide and 14.2% on mixed. The full edit cycles
used 11.2% and 9.5% less CPU, respectively. All edit and lifecycle archives
matched byte for byte and passed ZIP CRC checks. All 485 tests and the
workbook and LibreOffice round trips passed.

With published dependencies, a no-whitespace check on short text runs
reduced rich shared-string open CPU by 1.3%. The other four reader
workloads stayed within 0.6%, and the ASCII and Unicode boundary-space
holdouts were effectively flat. The Unicode holdout had wider timing
variation. All 129 tests passed, with 968 differential inputs covering
XML-only whitespace, Unicode boundaries, escapes, and preservation.
The short-text variant stays local.

Recognizing canonical boolean caches before XML whitespace trimming
used 1.6% less CPU on a boolean-heavy checklist and 1.2% less on the
mixed values scan. An all-padded checklist and numeric-wide iteration
stayed within 0.4%. Counts matched on all controls.

Reusing the DEFLATE workspace for streamed entries of 32–16,384 bytes
used 25.9% less CPU for 20,000 one-row sheets, 19.4% less for 2,048
one-row sheets, and 5.6% less for 4,096 eight-row sheets. The 50,000-row
single sheet used 1.5% less CPU. The three-sheet large control used
0.8% more, and the one-row single sheet used 0.08 ms more. All six
archives matched byte for byte and passed independent ZIP CRC checks.
The 32 standalone tests passed, including repeated workspace reuse
across changes in input length and byte distribution. The staged
experiment uses a generated copy of the short encoder to isolate the
workspace change while keeping the existing large encoder intact.
Static initialization selection in a single encoder source kept all six
CPU results within 1.8% of that experiment. Against the original writer,
the shared implementation saved 22.8% for 20,000 one-row sheets, 19.1%
for 2,048 one-row sheets, and 5.3% for 4,096 eight-row sheets. The two
large-sheet controls changed by at most 1.3%. Every saved archive matched
byte for byte and passed independent ZIP CRC checks. The shared build
passed all 32 standalone tests and 677 package tests.

Sharing the fixed Huffman tables across streams on the short-workspace
baseline removed the native 288-entry codeword loops and the table
allocations. Computed and literal top-level tables emitted identical
writer machine code. The computed version used 4.1% less paired CPU for
20,000 one-row sheets, with peak RSS rising from 58.9 MiB to 60.3 MiB.
The two large-sheet controls stayed within 0.5%. All six workbook shapes
produced byte-identical archives and passed ZIP CRC checks. All 359 raw
stream comparisons also matched byte for byte and passed zlib decoding.
Each arm passed 82 DEFLATE package tests and 32 workspace tests.

Applying the same change to the DEFLATE RC1 package pinned by XLSX's
published ZIP dependency used 2.2% less paired CPU on 20,000 one-row
sheets and 1.9% less on 2,048 one-row sheets. The two large-sheet controls
stayed within 0.5%. For a single one-row sheet the CPU median rose from
2.86 ms to 2.98 ms. All six archive shapes matched byte for byte and
passed CRC verification, and the candidate passed 132 XLSX tests and
31 DEFLATE package tests. The standalone DEFLATE commit is `d227944`.

On the 20,000-sheet case, median peak RSS rose from 85.1 MiB to 95.6 MiB.
With `MallocNanoZone=0`, a repeat used 3.3% less paired CPU and peak RSS
rose from 85.3 MiB to 92.4 MiB. Disassembly removed all four emitted
fixed-codeword construction loops. The matched follow-up profile's
8,751,849-byte archives matched and all 20,005 entries passed CRC checks.
Copying during list growth led the candidate with 380 of 735 samples,
followed by allocator page release at 154 and matchfinder zeroing at 53.

Replacing the initial distinct-literal byte table with four bitsets stayed
within 0.8% paired CPU on all six writer shapes. All 132 XLSX tests passed,
and outputs matched byte for byte and passed CRC verification. The probe
stayed local.

The ZIP RC5 ownership change alone on the fixed-table baseline reduced
paired CPU by 65.5% for 20,000 one-row sheets, from median 1.749 s to
0.560 s. Peak RSS fell from 86.4 MiB to 52.1 MiB. The 2,048 one-row and
4,096 eight-row workloads used 4.9% and 7.2% less CPU. Both large-sheet
controls stayed within 1.0%. Collecting output chunks in XLSX and
assembling them in one allocation used 2.9% less CPU on the largest
many-sheet fixture and increased peak RSS to 96.8 MiB. That probe stayed
local. Every archive from all three arms matched byte for byte and passed
independent CRC checks.

In matched 20,000-sheet profiles, copies from the fresh-allocation branch
of `RocList.reallocate` accounted for 965 of 1,758 baseline samples and
798 of 1,489 samples with the XLSX assembly change. With the ZIP change,
that branch had zero of 488 samples. Direct `memcpy` accounted for 9
samples, and the largest remaining frames were matchfinder zeroing (121),
DEFLATE processing (99), and CRC32 (57). The three sampled archives matched
and all 20,005 entries passed CRC verification.

Applying only the ZIP ownership change to the pinned RC5 release used
65.5% less paired CPU for 20,000 one-row sheets, from median 2.472 s to
0.853 s. Peak RSS fell from 114.2 MiB to 61.0 MiB. The 2,048 one-row and
4,096 eight-row workloads used 5.7% and 9.1% less CPU. All six archive
shapes matched byte for byte and passed CRC verification. The standalone
ZIP commit `e5060ea` passed 247 package and dependency tests and all 11
workbook and LibreOffice checks with the other published dependencies.

On the standalone build, the fresh-allocation copy path fell from 1,090 of
2,405 samples to 1 of 772. Zeroing was the largest remaining direct frame
at 192 samples, 189 from matchfinder setup. The two large-sheet controls
used 0.7% and 1.7% more CPU
in the main run and 3.6% and 1.7% more in a repeat. A 5 ms tiny case stayed
within 0.1% on repeat.

An eight-order split comparison isolated the change to the central-record
helper. On 20,000 one-row sheets the helper alone saved 63.2% CPU, while
changing only `Zip.add` used 6.5% more. Together they saved 65.9%. Both
large-sheet controls with the full change used 0.6–1.3% less CPU in this
run. All four builds produced byte-identical archives and passed CRC
verification. The full change stayed in the local ZIP commit.

On the ZIP ownership and fixed-table baseline, short DEFLATE workspace
reuse reduced paired CPU by 29.2% with explicit reuse in XLSX and 29.4%
with the same workspace carried inside the opaque ZIP writer. The internal
version used 17.1% less CPU for 2,048 one-row sheets and 6.2% less for 4,096
eight-row sheets. Its 20,000-sheet peak RSS went from 58.1 MiB to 57.8 MiB.
The two large-sheet controls used 3.3–3.5% more CPU. All archive bytes and
CRCs matched across the four-arm, eight-order matrix.

Sizing the matchfinder links to the shorter of the input length and the
window used 7.3% less CPU for 20,000 one-row sheets, 4.4% less for 2,048
one-row sheets, and 2.5% less for 4,096 eight-row sheets. Its large-sheet
controls stayed within 0.3%. The first variant can replace a reusable links
buffer on size changes, so it stayed separate from the published API.

Creating compressed slices when saving instead of retaining a second entry
list after opening reduced peak RSS from 16.2 MiB to 13.4 MiB on this
fixture. Both versions rejected an unreferenced stored entry with
mismatched sizes and produced byte-identical repacks.

A separate local roc-zip ownership patch reduced one repack of its 32,774
total entries from 2.173 s to 0.032 s and peak RSS from 67.1 MiB to 24.3 MiB
across five paired trials. The original profile put 1,506 of 1,709 samples
in `memcpy` during allocation growth. The ZIP writer now reuses its central
directory buffer. In a follow-up profile with both local ZIP patches, `memcpy`
accounted for 92 of 1,447 main-thread samples. A 65,536-entry ZIP64 archive was
byte-identical across the original and patched writer paths, and `unzip -t`
passed.

Two more local roc-zip changes avoid a repeated path lookup and skip building
ZIP64 extra fields for ordinary central-directory headers. On top of the
buffer patches, median time for 60 saves fell from 0.632 s to 0.497 s across
five paired trials with byte-identical output. Direct hashing samples fell
from 232 of 1,447 to 155 of 1,516. Applying the same single lookup to ZIP
directory reads separately reduced median wall time for 100 opens from
0.70 s to 0.59 s across eight pairs. Mixed and many-sheet open controls
stayed within 0.01 s of their original median CPU times.

A standalone patch against the published ZIP source uses one insertion
for each exact path during directory read. With the current XLSX path
index, six matched trials used 14.8% less CPU on 32,774-entry opens and
14.7% less on ZIP64. Mixed, many-sheet, and shared-string opens changed
by at most 1.0%. With grouped fixed-header reads, the many-entry and ZIP64
reductions were 14.3% and 13.7%. On the staged indexed
ZIP build, grouping alone cut many-entry open CPU by 1.8% and ZIP64 open
CPU by 1.6%. Both ZIP patches are local overrides.
With the single-insertion override, edited and bulk repacked archives
matched byte for byte and passed independent CRC verification. The paired
save results ranged from 1.1% faster for mixed edits to 2.0% slower for
ZIP64 bulk repacks.
In matched 500-open samples, direct hash runtime samples fell from 227 of
1,518 main-thread samples to 125 of 1,519.

Using Roc's checked little-endian reads for fixed ZIP fields reduced median
CPU time for 140 many-entry opens from 0.877 s to 0.848 s across six pairs.
Many-sheet and mixed open controls changed by less than 1%.

Writing those fields with Roc's little-endian append reduced median CPU time
for 60 many-entry saves from 0.403 s to 0.378 s. Mixed save CPU time held
steady. The ordinary, streamed-copy, and buffered-copy ZIP64 paths each
produced byte-identical archives before and after the change. Samples in
the central-header routine fell from 141 of 1,516 to 77 of 1,511.

Another local ZIP prototype keeps the validated directory with its source
bytes. Bulk saves visit each entry once and retain its original path, so
they can reuse the duplicate-path check from open. Across four paired
trials, median CPU time for 80 saves of the 32,774-entry workbook dropped
from 0.543 s to 0.196 s. With an edited worksheet it dropped from 0.663 s
to 0.328 s. Ordinary open controls changed by less than 1%. The edited
and unchanged archives matched byte-for-byte across both builds. Hashing
accounted for 339 of 2,265 samples before the change and did not appear in
the 2,279-sample follow-up.

The edited-save profile still showed 330 of 2,281 samples in hashing.
Tracking replacements and removals by their original ZIP entry positions
reduced median CPU time for 100 edited saves from 0.394 s to 0.313 s across
four pairs on the many-entry fixture. The edited mixed control was flat,
and both builds produced byte-identical archives. String hashing did not
appear in the 2,275-sample follow-up.

The local streamed-save path also reuses the validated directory, advancing
one entry at a time. For 60 many-entry saves, median CPU time fell from
0.456 s to 0.211 s and peak RSS from 25.0 MiB to 15.8 MiB. Bulk save times
held steady. The first-chunk control kept the same peak RSS. Streaming to
disk produced matching bytes for mixed, many-entry, and 65,536-entry ZIP64
workbooks. The follow-up stream profile contained no path-hashing frames.

Appending retained ZIP members directly from their validated source ranges
reduced median paired CPU by 16.0% for whole repacks and 16.4% for chunked
repacks of the 32,774-entry workbook. Repacking the same workbook with an
edited sheet used 14.0% less CPU. The large opaque-member control used 1.9%
less CPU, and mixed editing stayed within 0.2%. All five matched runs per
workload returned the same byte counts. Saved archives matched byte for
byte, and independent ZIP CRC verification passed for whole and chunked
outputs. The local ZIP patch passed 123 ZIP checks and 227 XLSX dependency
checks.
In follow-up profiles of 4,000 repacks per build, both serialized the same
15.7 GB. The retained-entry loop and central-directory header construction
accounted for the largest sampled stacks after the change.

Grouping adjacent fixed central-directory fields into little-endian words
saved 0.9% paired CPU on whole many-entry repacks, 1.3% on edited repacks,
and 0.7% on chunked repacks. Mixed editing and the opaque-member control
stayed within 0.4%. All five matched runs per workload produced the same
counts. Saved archives were byte-identical and passed independent CRC
verification. The ZIP tests covered all 46 fixed header bytes and the ZIP64
sentinel combinations.

Reserving the bulk central directory from the sizes of the first 64 emitted
entries reduced median paired CPU by 21.0% on whole many-entry repacks and
10.1% on edited repacks against the direct-source-range build. The estimate
uses the validated entry count, applies at 1,024 entries or more, and is
capped at the input archive size.
Mixed editing, streaming, first-chunk iteration, and the opaque-member
control stayed within 0.7%. All five matched runs per workload had identical
counts, saved archives matched byte for byte, and independent CRC checks
passed. The reservation passed 124 ZIP checks, including all-remove output.
In matched 4,000-repack profiles, peak physical footprint rose from 14.8
MiB to 15.3 MiB. Both runs serialized the same 15.7 GB.

Delaying the estimate until a quarter of the input entries had been written
used 1.7% less CPU on a dense direct-ZIP repack and 1.5% less when the first
64 entries were kept and nearly all remaining entries were removed. A
control that removed entries after the quarter mark used 0.7% more CPU.
All five matched runs per case saved byte-identical archives and passed
independent CRC checks. The sparse case avoids the early reservation.

With the local ZIP header and buffer patches and the slicing-by-16 CRC32 draft, a
three-second profile of the wide iterator attributed 414 of 2,278 main-thread
samples to the XML subtree reader. The shared-string open profile attributed
511 of 2,276 to the namespaced source fold. The mixed lifecycle profile
showed both the XML subtree reader and DEFLATE compression, with 161 and 129
of 2,262 main-thread samples respectively.

On a 2,048-sheet workbook, reusing relationship type names and returning
already normalized part paths reduced median wall time from 1.959 s to
1.815 s for 110 opens across five alternating trials. Sheet counts and peak
RSS matched.

Collecting the workbook's sheet entries and date settings in one XML walk
reduced median CPU time for 60 opens of the 2,048-sheet workbook from
0.607 s to 0.522 s. For 20,000 opens of the ordinary mixed workbook it fell
from 0.677 s to 0.622 s. These are five paired trials with matching sheet
counts. The shared-string and many-ZIP-part controls stayed within 1%.

Selecting all 2,048 sheets by name after each of eight opens took 0.600 s
before switching to Roc's built-in ASCII case-insensitive comparison and
0.178 s afterward. This removes repeated normalization of candidate names.
In a mixed scan of 192 named sheets, median wall time went from 0.776 s to
0.754 s. Both results use four paired trials. The single-sheet control
stayed within run variation.

Retaining a worksheet-name dictionary constructed inside the XML fold
used 11.1% less CPU for repeated 2,048-sheet lookups and 112.8% more
for opening the same workbook alone. Direct copy samples rose from 61
to 230 across 1,519 main-thread samples per arm. The insertion path
repeatedly copied reference-counted dictionary entries as it grew.

Building a pre-sized worksheet-name index after validation saved 57.1%
CPU for repeated selections on the 2,048-sheet workbook and 9.0% on the
192-sheet workbook. The 2,048-sheet open-only control used 1.0% more CPU.
Named reads on one and 192 sheets stayed within 0.4%. Workbooks with at
least 64 worksheets use the index. It records only selectable worksheets,
while validation still detects name collisions across all tabs.
With the boolean-cache change also present, the 2,048-sheet selection
gain held at 57.1% and open-only CPU rose 2.3%. In the matched profiles,
direct samples in the benchmark's selection loop fell from 890 of
1,519 to nine of 1,517. Both arms resolved 819,200 names.

The row iterator now retains only the fields it uses. On wide
iteration, its median peak RSS was 18.2 MiB versus 21.1 MiB with the
original index build, with substantial variation across runs. CPU
stayed within 0.2% on wide iteration and was flat on the first-row
control. The mixed values scan used 0.7% less CPU. All counts matched.

On a workbook with 20,737 cell formats, classifying each referenced custom
number format once reduced median time for six opens from 0.885 s to 0.829 s
across four interleaved trials. Two 32-open profiles showed samples in the
stylesheet callback fall from 125 to 40. The five-style control stayed
within run variation.

Reading relationship attributes once and avoiding repeated dictionary work
reduced median CPU time from 0.454 s to 0.432 s on the 2,048-sheet fixture
with local dependency overrides. The ordinary-workbook control improved
by 1.8%, and sheet counts matched across five pairs.

Collecting custom definitions and cell-format IDs in one stylesheet walk
keeps forward references valid and preserves error priority. With the
relationship change included and the published dependencies, four opens
of the 20,737-format workbook dropped from 0.413 s to 0.250 s in median CPU
time. Ten thousand opens of the five-format fixture fell from 1.603 s to
1.082 s, and 35 opens of the 2,048-sheet workbook fell from 0.306 s to
0.287 s. These are medians from five paired trials with matching counts.

Validating style-entry descendants without building their trees reduced
median paired CPU time by 6.7% on the 20,737-format workbook and 3.1% on the
five-format control, with local dependencies. Mixed iteration stayed within
0.2%. Five pairs per workload produced matching counts. All 2,089 stylesheet
differential cases matched, including namespace errors and malformed children.

In a follow-up style-heavy profile with the draft CRC32 override, the XML
start-tag lexer accounted for 298 of 1,667 main-thread samples and attribute
namespace resolution for 116. Reallocation accounted for 122 samples whose
caller was absent from the sampled stack. A first-byte filter before the
full duplicate-attribute check changed paired CPU by at most 0.9% across
the styles and worksheet controls. The focused lexical comparison passed
229 tests, including duplicate diagnostics and collisions. The filter
stayed local.

Using the prepared subtree reader to validate style descendants while
discarding their values reduced median paired CPU by 7.2% on both the
unprefixed and prefixed style-heavy workbooks. The five-format control used
1.0% more CPU. Mixed and prefixed-wide iteration used 1.6% and 0.5% less,
respectively. Counts matched in all five pairs per workload and all 2,089
stylesheet comparisons matched, including namespace rebindings and error
priority. The package passed 618 tests. The prepared reader currently uses
a local parser override. Lexical start-tag parsing and list allocation
remained visible in the follow-up profile.

Reserving ten temporary attribute slots for direct `cellXfs` children used
9.5% less paired CPU on the heavy stylesheet and 5.9% less on its prefixed
version. Opening the five-format and narrow-attribute controls used 8.0%
and 8.3% more CPU. Six pairs per workload produced matching counts, and
the package passed 617 tests, including comparisons for expanded attribute
capacity and XML diagnostics. This version of the reservation stayed local.

Gating reservation on a declared count of at least 64 and a preceding
entry with at least eight attributes kept the heavy gains at 9.5% and 7.3%
for ordinary and prefixed XML. The same build still used 9.6% more CPU on
the five-format workbook and 4.4% more on the narrow-attribute control,
where the gate reserved nothing. Counts matched and 621 tests passed.
The gated prototype stayed local.

Splitting the ordinary and reserving lexer callbacks into separate
specializations still used 8.2% more CPU on the five-format control. The
heavy and prefixed-heavy gains fell to 3.1% and 1.4% in that comparison.
The separate callbacks passed 621 tests and stayed local.

A separate stylesheet traversal using the published namespace source fold
stayed within 0.7% paired CPU on the heavy and prefixed-heavy fixtures.
Mixed iteration used 3.1% more CPU in the same comparison. All 120 tests
passed, including the original-reader replay for alternate content and
diagnostic precedence. The source-fold prototype stayed local.

The `formats` shape creates 200 long custom number formats. Use `open` to
measure stylesheet loading and `values` to check the numeric cell totals.

```sh
python3 examples/bench/make_fixture.py /tmp/xlsx-formats.xlsx --shape formats
roc build --opt=speed --debug --output=/tmp/xlsx-bench examples/bench/main.roc
/tmp/xlsx-bench /tmp/xlsx-formats.xlsx open 500
examples/bench/profile.sh /tmp/xlsx-formats-profile open 200 6000 3 formats
```

An opening profile of a workbook with 200 long custom formats attributed
711 of 1,666 main-thread samples to format classification, including the
allocation and release of temporary byte lists. Reading date and elapsed
time tokens directly from the code's bytes reduced median paired CPU by
48.2% for the generated fixture and 38.2% for the other long-format workbook
with published dependencies. The typed workload used 0.3% more CPU and
matched checksums across 369,000 cells. The style-free prefixed-wide control
used 2.9% more CPU in the first screen and stayed within 0.1% in twelve
repeat pairs. The scalar classifier matched 27,000 reference cases and is
applied in XLSX. The same long-format profile attributed 97 of 1,622
samples to classification after the change. The `formats` profiling command
also checked numeric totals across 1.2 million cells in `values` mode.

## Wide rows and shared-string tables

Use `--shape wide` for 256 rows of 1,024 alternating numeric and shared-string
cells, or `--shape shared` for 250,000 unique 31-byte strings referenced once
each in reverse order. Pass `--rows` to change the row count for any shape.

```sh
python3 examples/bench/make_fixture.py /tmp/xlsx-wide.xlsx --shape wide
python3 examples/bench/make_fixture.py /tmp/xlsx-shared.xlsx --shape shared
/tmp/xlsx-bench /tmp/xlsx-wide.xlsx iterate 1
/tmp/xlsx-bench /tmp/xlsx-shared.xlsx open 10
examples/bench/profile.sh /tmp/xlsx-wide-profile iterate 256 12 3 wide
examples/bench/profile.sh /tmp/xlsx-shared-profile open 250000 16 3 shared
```

The original wide-row profile was dominated by XML tokenization and ZIP CRC
checking. The large shared table also showed time building and discarding
one XML subtree per string. The reader now accumulates shared strings from
namespace-aware XML events. On Apple silicon with Roc 0.1.0-RC2, five alternating
trials of four opens on the shared fixture gave a median of 2.291 s before
the change and 1.119 s after it. Median peak RSS was 44.86 MiB before and
44.81 MiB after. These timings exclude worksheet parsing.

With roc-parser 7.0.0 and the local CRC32, DEFLATE, and ZIP changes, the XML
subtree builder accounted for 314 of 2,278 mixed-row samples and 405 of
2,282 wide-row samples. The XLSX cell decoder accounted for 149 and 215
samples respectively. Each profile ran the iterator against the same
worksheet for 20 scans and verified its row and cell counts.

Reading a cell's sole SpreadsheetML value child directly reduced median
paired CPU time by 2.8% on mixed iteration, 7.9% on wide iteration, 6.5% on
prefixed wide iteration, and 7.9% on wide collection. Each comparison used
six matched trials of two scans with those same dependencies, with identical
row and cell counts and row-number sums. A separate address-attribute shortcut
changed median CPU time by at most 1.2% and stayed in scratch.
In a follow-up wide profile, the decoder fell from 215 of 2,282 samples to
154 of 2,281. The XML subtree builder still had the most samples at 411.

Reading a formula followed by its cached value directly reduced median
paired CPU time by 8.8% on a formula-heavy wide sheet and 2.2% on mixed
iteration. The regular wide iteration, prefixed wide iteration, and wide
collection controls stayed within 0.5%. Each case used five pairs of two
scans with the local cleared-frame parser and archive dependencies. The
formula-heavy fixture uses numeric caches with `<f>ROW()+1</f>` before each
`<v>`. Counts matched, as did 2,079 differential cases covering formulas,
cache types, error priority, namespaces, and numeric spelling.
In a formula-heavy follow-up profile, cell decoding fell from 215 of
2,279 samples to 145 of 2,276. The XML subtree builder remained the largest
single cost at 446 samples.

With the published dependencies, a 42-scan profile of the formula-heavy
sheet accounted for 11,010,048 cells. The subtree builder took 415 of
2,284 main-thread samples at the top of the stack. The allocation site for
a text leaf's singleton child list contained 72 inclusive samples.
Trying the validated parent namespace before the two SpreadsheetML URI
checks kept median paired CPU within 0.5% on published dependencies and
within 0.9% on local dependencies. All five workloads per dependency set
reported the same row and cell counts and row-number sums.

Reusing the expected row digits in A1 addresses reduced median paired CPU
by 1.5% on formula-wide iteration, 2.1% on wide iteration, 1.7% on
prefixed-wide iteration, and 2.2% on wide collection with published
dependencies. The mixed control stayed within 0.2%. Counts and row-number
sums matched across five pairs per workload. Eleven follow-up pairs saved
about 1.8% on wide collection with either allocator configuration. Paired
peak RSS rose by 13.8% with the default configuration, where the standalone
medians were 111.3 MiB and 114.9 MiB. Paired RSS stayed within 0.2% with
`MallocNanoZone=0`. Across three further sampled pairs of ten scans, the
reported peak physical footprint was 63.8–64.0M in the control and
64.0–64.3M with the change.

Reusing an explicitly authored row number on narrow rows saved 1.4%
median paired CPU on mixed sheets and 2.1% on entity-heavy sheets. Wide,
prefixed, formula-heavy, and sparse controls stayed within 0.5% across
five pairs. Counts and row-number sums matched. On wide iteration, RSS
varied across runs. Three sampled pairs reported peak physical footprints
of 13.9–15.5M in the control and 13.1–13.7M with the change. Focused tests
cover padded A1 references, explicit plus signs, implicit rows, and the
priority of reference errors over cell order errors.

An opt-in compact text-node prototype bypasses the singleton list in that
subtree builder. In parser-only benchmarks using identical worksheet XML,
median paired CPU fell by 9.2% on formula-wide, 6.6% on wide, 1.7% on mixed,
and 2.3% on entity-heavy data. Each workload used five pairs of three scans
and reported the same row and child counts. Expanded trees, typed diagnostics,
and deferred row errors also matched in targeted parser tests.

The complete compact XLSX reader used 1.4% less CPU on formula-wide
iteration, 1.5% more on mixed data, and 1.3% more on entity-heavy data.
Plain wide iteration, prefixed-wide iteration, and wide collection stayed
within 0.4%. Both builds passed focused rich text, namespace, markup
compatibility, and lazy error-order tests. The prototype stayed local.
In a matched two-second mixed-workbook profile, the subtree builder fell
from 267 of 1,523 top-of-stack samples to 173 of 1,518. The primary
reference-count decrement routine rose from 98 to 139 samples. Both
profiled runs read 3 million cells across 12 scans.

Consuming the compact node variants directly recovered a 6.6% CPU gain on
formula-wide iteration and about 2.1% on wide iteration and collection.
Mixed iteration used 0.9% more CPU. With the stock node layout, transferring
the root's completed child list with exact capacity reduced CPU by 0.4–2.0%
across seven cases, including five iteration workloads, wide collection,
and mixed opening. Five matched runs per case preserved all reported counts.
A focused parser test covers exact capacity for root and nested child lists.

Projecting resolved worksheet element names to a small tag before they enter
the parser stack cut median paired CPU by 21.2% on formula-wide iteration,
11.2% on mixed rows, 9.6% on entity-heavy rows, 15.5% on wide iteration,
12.9% on prefixed-wide iteration, and 15.2% on wide collection. Styles-heavy
opening stayed within 1.1%. The six paired runs per workload used the same
local archive dependencies and reported identical counts. Wide-iteration
median peak RSS was 13.3 MiB in the control and 16.1 MiB in the prototype.
The parser still resolves namespaces and retains expanded attribute names
before projecting the element tag. Full typed workbook and LibreOffice
checks also passed with the published archive dependencies.

With published ZIP and CRC, the projected reader used 19.7% less CPU on
formula-wide iteration, 10.1% less on mixed rows, 8.6% less on entity-heavy
rows, 14.9% less on wide iteration, 12.1% less on prefixed-wide iteration,
and 14.2% less on wide collection. Styles-heavy opening stayed within 0.5%.
Each workload used five alternating pairs and returned the same counts.
Four benchmarks of the parser's existing `.element()` API stayed within
0.5% CPU. Repeating the large whole-document comparison reversed the
measured direction, leaving that result inconclusive.
In the matched mixed-workbook profiles, subtree construction fell from
199 of 1,512 top-of-stack samples to 148 of 1,515. ZIP CRC checking was the
largest remaining stack in the projected build at 168 samples. Both runs
read 3 million cells over 12 scans.

Replacing only the transitive CRC32 dependency in the projected reader
with draft PR head `8570996` reduced median paired CPU by 10.0% on
formula-wide iteration, 8.2% on mixed iteration, 17.3% on entity-heavy
iteration, 0.7% on wide collection, 16.5% on styles-heavy opening, and
18.6% on shared-string opening. On the 169 MB stored worksheet, one
first-row scan used 80.2% less CPU. Slicing-by-32 used 82.6% less CPU on
that first-row scan. Each configuration reported the same counts across
six paired runs per case. The exact draft passed all 132 ZIP tests and
reached all ten streaming fuzz goals in its smoke suite.

In two-second profiles of the same mixed workbook, checksum samples fell
from 169 of 1,513 with the released CRC32 to 34 of 1,513 with the draft
and 29 of 1,516 with slicing-by-32. Subtree construction was the largest
stack with both replacements.

On approximately 1 GiB of direct checksum input, the five-trial median
CPU time was 0.326 s for the draft, 0.303 s for two states with the same
16 KiB tables, 0.306 s for four states, and 0.248 s for slicing-by-32.
Two states with the 32 KiB tables took 0.304 s. The two new prototypes
matched zlib in one-shot and streaming comparisons.

With both the projected reader and draft CRC32, transferring the root
child buffer reduced median paired CPU by 0.5–1.0% across seven cases.
Bulk trimming stayed within 0.9%, and replacing the staging slot for a
single-child element stayed within 1.2%. All three experiments preserved
workbook counts and passed the package checks.

A local projection prototype stored the text of a cell's sole value child
directly on the cell node. With the draft CRC32 dependency, it reduced
median paired CPU time by 2.1% on wide iteration, 1.8% on prefixed-wide
iteration, and 2.5% on wide collection. Formula-wide, mixed, entity-heavy,
and styles-heavy controls stayed within 0.5%. All five pairs per workload
reported the same counts, and all 459 package checks passed.
Reusing the staging slot for this packed node increased savings to 3.6%
on wide iteration, 2.4% on prefixed-wide iteration, and 3.4% on wide
collection in a separate six-pair comparison against the same base.

Passing validated, unqualified cell attributes directly to the projected
reader reduced median paired CPU time by 10.6% on wide iteration, 9.9% on
wide collection, 5.1% on mixed iteration, 4.5% on formula-wide iteration, and
4.0% on entity-heavy iteration. Prefixed-wide iteration used 1.1% more CPU,
and styles-heavy opening used 2.0% more. A variant that combined the
attribute scans and accepted prefixed element names saved 3.9% on
prefixed-wide iteration and 5.1% on wide iteration. All six pairs per
workload reported the same counts. The local prototypes passed 349 parser
tests and 461 package and dependency tests each, including expanded-name
errors, namespace declarations, and scoped fallback.
In matched two-second mixed profiles, the subtree builder fell from 201 of
1,512 top-of-stack samples to 180 of 1,513. Lexical start-tag parsing fell
from 121 to 103 samples. On wide rows, the builder rose from 234 to 256
samples, while lexical start-tag parsing fell from 149 to 128. The raw
path still compared the same 57-byte SpreadsheetML namespace URI at nested
starts, which showed up in the builder's most sampled instructions.

Combining raw attributes, packed cell values, and numeric-cache byte reuse
reduced median paired CPU time by 14.2% on wide iteration, 14.1% on wide
collection, 6.7% on formula-wide iteration, 6.1% on mixed iteration, 4.5%
on entity-heavy iteration, and 1.9% on prefixed-wide iteration. Styles-heavy
opening used 2.6% more CPU. The six matched runs per workload reported the
same counts, and all 461 package and dependency tests passed. The projection
changes require a local parser override.

Classifying the default namespace once per stable subtree and projecting
validated local names directly reduced median paired CPU time further
against the raw-attribute build. Formula-wide iteration used 11.0% less,
wide iteration 8.4% less, wide collection 8.0% less, mixed iteration 5.4%
less, and entity-heavy iteration 4.7% less. Prefixed-wide iteration used
1.1% more CPU and styles-heavy opening stayed within 0.2%. All five pairs
per workload reported the same counts. The parser and workbook checks
covered prefixed roots with a different default namespace, Strict
SpreadsheetML, markup-compatibility fallbacks, and namespace rebinding.
In matched mixed profiles, the subtree builder fell from 170 of 1,516
top-of-stack samples to 156 of 1,517. It remained the largest stack. On the
wide fixture it accounted for 227 of 1,512 samples, followed by lexical
start-tag parsing at 170 samples.

On that prepared-default baseline, caching the subtree root's validated
prefix binding reduced prefixed-wide iteration CPU time by 22.6%. It used
10.2% more CPU on unprefixed wide collection. Keeping the immediate parent
in local state and using a list only for deeper parents, with packed cell
values and numeric-cache byte reuse, reduced CPU time by 7.9% on wide
iteration and collection, 5.4% on prefixed-wide iteration, 4.0% on
formula-wide iteration, and 1.9% on mixed iteration. All six matched runs
per workload reported identical counts.

The ASCII name-character bitmask stayed within 1.0% CPU on these reader
workloads. Converting short XML names directly from a byte sublist increased
CPU time by 6.7–13.0% on worksheet scans and 23.3% on styles-heavy opening.
Both scanner prototypes passed their parser checks. Their changes stayed
local.

Choosing the prefix-aware builder once per prefixed row, alongside the
local parent slot and packed values, reduced median paired CPU against
the prepared-default baseline by 28.2% on prefixed-wide iteration, 7.7%
on wide iteration and collection, 3.8% on formula-wide iteration, and 2.0%
on both mixed and entity-heavy iteration. Styles-heavy opening was within
0.1%. All six matched runs per workload reported the same counts. The
parser's 6,500 differential cases also matched callback order, child-list
capacity, cursor state, and typed errors against the reference builder.
The independent workbook oracle and LibreOffice round trips passed with
published archive dependencies. In matched samples, both profiled workbooks
returned 6,553,600 cells in 25 scans. Subtree construction remained the
largest stack at 282 of 1,511 samples on wide iteration and 283 of 1,510 on
prefixed-wide iteration. Its most sampled instructions moved loop state
between stack slots.

With the same CRC32 override in both builds, the selected parser prototype
reduced median paired CPU against the current worktree and published parser
by 36.0% on prefixed-wide iteration, 35.6% on wide iteration, 34.7% on
formula-wide iteration, 34.2% on wide collection, 22.5% on mixed iteration,
and 19.2% on entity-heavy iteration. Styles-heavy opening used 2.0% more CPU.
Separating the immediate parent's fields reduced CPU by a further 1.8–3.8%
on the six worksheet workloads. The alternative that kept a tagged open
value used 1.5% more CPU on prefixed-wide iteration and stayed within 0.3%
on the other worksheet workloads. All six matched runs per case reported
the same counts. Both layouts passed the 6,500-case parser differential.

Decoding a sole value child directly after reference and style validation
reduced paired CPU in the published-parser build by 1.8% on mixed iteration,
1.1% on wide collection, and 0.9% on wide iteration. The other controls
stayed within 0.9%. In the projected build the equivalent shortcut saved
2.9% on wide iteration, 3.3% on wide collection, and 2.6% on prefixed-wide
iteration. It stayed within 1.1% on the other cases.

The prototype now uses one namespaced projection method, which chooses the
default or prefixed path from the opening tag. With separate parent fields
and the packed-value shortcut, it reduced median paired CPU further against
the selected parser prototype by 6.1% on prefixed-wide iteration, 5.5% on
wide iteration, 4.8% on wide collection, and 2.9% on mixed iteration.
Formula-wide and entity-heavy iteration improved by 1.4% and 1.5%,
respectively. Styles-heavy opening stayed within 0.6%. All four matched
runs per workload reported the same counts.
The consolidated build passed 475 checks, the 6,500-case builder
differential, and the independent workbook and LibreOffice oracles. In
matched profiles, subtree construction fell from 274 of 1,510 samples to
245 of 1,514 on wide rows and from 257 of 1,511 to 238 of 1,509 on
prefixed-wide rows. The builder remained the largest stack, with samples
concentrated around the element-start callback.

In a direct comparison against the current worktree with the published
parser and the sole-value change applied, the consolidated prototype used
38.6% less CPU on prefixed-wide iteration, 38.2% less on wide iteration,
37.1% less on wide collection, 35.7% less on formula-wide iteration, 24.4%
less on mixed iteration, and 24.0% less on entity-heavy iteration.
Styles-heavy opening was within 0.1%. Both builds used the same draft CRC32
override, and all five matched runs per workload reported identical counts.
With published CRC32 in both builds, the same comparison saved 35.6% on
prefixed-wide iteration, 35.2% on wide iteration, 34.1% on wide collection,
33.0% on formula-wide iteration, 22.4% on mixed iteration, and 17.2% on
entity-heavy iteration. Styles-heavy opening used 0.7% more CPU. All five
matched runs per workload reported identical counts.

The parser patch rebases directly onto the published 7.0.0 sources and
changes only `XmlCore.roc` and `XmlNsCore.roc`. The XLSX consumer patch is
tested with the production ZIP and CRC32 pins. The full `roc bump` check
fails while reading the published 7.0.0 API because it references the
private `JsonWorkspace` type. A local check scoped to `Parser` and `Xml`
likewise stops on the published `XmlCore.ChunkDecoder` type. These failures
occur before either comparison reaches the candidate API.

With the range and lookahead changes rebased onto the current XLSX worktree,
six matched trials per case reduced median paired CPU by 48.4% on prefixed
wide iteration, 44.8% on wide iteration, 43.4% on wide collection, 41.6% on
formula-wide iteration, 28.6% on mixed iteration, 23.2% on typed value
conversion, and 22.2% on entity-heavy iteration. All row and cell counts
and typed value checksums matched. Styles-heavy open used 1.3% less CPU,
and shared-string open used 3.4% more before the no-attribute fold change.

With the final no-attribute fold, plain, prefixed, and rich shared-string
opens used 4.7%, 9.2%, and 5.0% less paired CPU than the published build.
Prefixed-wide and mixed scans retained gains of 48.7% and 28.4%. The final
local bundle passed 3,153 parser tests, 480 XLSX and dependency tests, and
the workbook and LibreOffice oracles. The follow-up prefixed-wide profile
attributed 277 of 1,523 main-thread samples to the published ZIP checksum loop.

On the consolidated baseline, splitting qualified names directly in the
source string reduced median paired CPU by 6.4% on prefixed-wide iteration,
4.0% on styles-heavy opening, 1.8% on wide collection, and 1.3% on wide
iteration. Mixed, formula-wide, and entity-heavy iteration stayed within
1.0%. All four matched runs per workload returned the same counts. The
splitter matched 324 comparisons covering the original QName diagnostics.
Using the split operation for every name used 4.7% more CPU on formula-wide
iteration and 7.1% more on styles-heavy opening than the version with a
separate unprefixed check. Prefixed-wide iteration stayed within 0.4%.
Removing the unit context from the subtree builder and using one-byte
attribute names to bypass namespace scans each stayed within 0.9% CPU.
The stateless builder also matched 6,500 parser differential cases.
In matched profiles after the QName change, the subtree builder remained
the largest stack at 286 of 1,517 samples on prefixed-wide iteration and
299 of 1,510 on wide iteration. Both profiled runs returned 6,553,600 cells.

Recognizing an ordinary tag at the current position before calling the
content scanner reduced median paired CPU by 5.8% on prefixed-wide
iteration, 5.4% on formula-wide and wide iteration, 5.5% on wide collection,
3.0% on mixed iteration, and 1.8% on entity-heavy iteration. Styles-heavy
opening stayed within 0.4%. All four matched runs per workload returned
the same counts. The 8,500-case parser differential included comments,
processing instructions, CDATA, and truncated input.

Using the known opening prefix to project matching element starts directly
reduced CPU by 3.6% on prefixed-wide iteration. All six other controls
stayed within 0.5%. Splitting the same prefix and passing it through the
general QName dispatch saved 2.5% on prefixed-wide iteration.

Combining direct opening-prefix projection with ordinary-tag recognition
reduced median paired CPU by 9.8% on prefixed-wide iteration, 5.1% on wide
iteration, 4.8% on formula-wide iteration, 4.7% on wide collection, 2.4%
on mixed iteration, and 2.0% on entity-heavy iteration. Styles-heavy opening
stayed within 0.3%. All six matched runs per workload reported the same
counts. The combined build passed 468 checks, the scanner differential, and
independent workbook and LibreOffice round trips.
Subtree construction remained the largest stack in both matched wide
profiles, accounting for 347 top-of-stack samples in each. Each run read
6,553,600 cells across 25 scans.

Checking a matching close spelling before passing the source string to the
diagnostic parser reduced median paired CPU by 5.6% on formula-wide
iteration, 4.5% on wide iteration, 4.2% on prefixed-wide iteration and wide
collection, 3.8% on mixed iteration, and 2.7% on entity-heavy iteration.
Styles-heavy opening changed by less than 0.5%. The shortcut matched 208
lexical comparisons against the original close parser, along with the
8,500-case scanner differential.

Keeping the opening name as a validated byte range through the attribute
loop reduced CPU by 2.2% on wide collection, 2.1% on wide iteration, 1.7% on
formula-wide iteration, 1.3% on entity-heavy iteration, and 1.1% on mixed
iteration. Prefixed-wide iteration and styles-heavy opening stayed within
0.1%. Both experiments used five matched runs per workload with identical
counts. The delayed opening name matched 2,721 lexer comparisons.

Combining the opening-name and closing-position changes reduced median
paired CPU by 7.3% on formula-wide iteration, 5.4% on wide iteration, 5.3%
on wide collection, 4.6% on mixed iteration, 4.4% on prefixed-wide iteration,
and 3.3% on entity-heavy iteration. Styles-heavy opening stayed within
0.1%. All six matched runs per workload reported the same counts. The
prototype passed 468 package checks, the scanner and lexer differentials,
and independent workbook and LibreOffice round trips.
Subtree construction remained the top sampled stack, with 280 of 1,515
samples on wide iteration and 354 of 1,515 on prefixed-wide iteration.

Returning the already validated name end with each start tag eliminated the
later string-length lookup. It used 1.6% less CPU on formula-wide iteration
and stayed within 0.8% on the other controls. Recognizing an ordinary tag
before the leaf-lookahead scanner call saved 2.4% on both wide iteration
fixtures and 1.4% on mixed iteration. The combined changes saved 4.9% on
prefixed-wide iteration, 3.7% on formula-wide and unprefixed wide iteration,
3.5% on wide collection, 1.9% on mixed iteration, and 1.7% on entity-heavy
iteration. Styles-heavy opening used 0.6% more CPU. All five matched runs
per workload reported the same counts. The combined build passed 468
package checks, the scanner differential, and the workbook and LibreOffice
round-trip checks.
Subtree construction remained the largest sampled stack at 308 of 1,514
samples on prefixed-wide iteration and 247 of 1,514 on wide iteration.

Two follow-up lexer variants matched the baseline's results across six
paired runs on seven workloads. Checking up to eight plain ASCII attribute
bytes before calling the block scanner changed paired CPU by at most 1.1%.
Carrying only linear duplicate-check state through the first 16 attributes
increased CPU by 1.6% to 6.7%. Both passed 468 package checks and their
lexical differential suites. The combined prototype uses the original
attribute scanner.

The range-based worksheet reader and indexed ZIP repack paths were also
built together. The control used the XLSX package's published dependencies.
Both builds used published CRC32 2.0.1. Each row reports the median paired
CPU change over five runs of the same benchmark driver.

| Workload | Paired CPU change |
| --- | ---: |
| Mixed, iterate | −27.5% |
| Wide, iterate | −44.5% |
| Wide, collect | −42.9% |
| Prefixed wide, iterate | −48.4% |
| Numeric and date cells, convert values | −21.8% |
| Styles-heavy, open | −2.2% |
| Shared strings, open | +3.6% |
| Stored worksheet, take first row | −0.1% |
| Many parts, whole repack | −72.4% |
| Many parts, chunked repack | −68.6% |
| Mixed, whole repack | −19.6% |
| Mixed, chunked repack | −2.8% |

Reader totals and typed checksums matched. Whole and streamed repacks
produced the same bytes across both builds for the mixed and 32,774-entry
workbooks. All members passed independent ZIP CRC checks. The integrated
build passed 596 package tests, the ZIP/XML oracle, and LibreOffice round
trips. A follow-up prefixed-wide profile recorded 278 of 1,513 samples in
the published CRC32 loop, the largest individual frame. These measurements
use local parser and ZIP source overrides.

Replacing either dependency on its own reproduced the shared-string open
increase at about 4% CPU. In the integrated profile, namespace resolution
and string reference-count releases accounted for more samples. The
published checksum loop compiled to the same instructions in both builds.

An early return for source events without attributes reduced paired open
CPU by 8.7% on shared strings, 6.3% on rich shared strings, and 2.2% on
prefixed shared strings against the combined prototype. Mixed and prefixed
wide scans stayed within 0.5%. All five pairs per workload matched reader
totals. In five direct pairs against the published-dependency control,
ordinary shared-string open used 5.1% less CPU. The updated prototype
passed 597 package tests, including a check for unchanged tag spans,
prefix resolution, and default namespace restoration. It also passed the
ZIP/XML oracle and LibreOffice round trips. The published CRC32 loop remained
the largest individual frame at 353 of 1,514 samples during shared-string
opening.

Replacing CRC32 2.0.1 with the draft slicing-by-16 implementation in that
same local build reduced median paired CPU by 19.8% on shared-string open,
17.4% on styles-heavy open, 16.9% on prefixed-wide iteration, 14.3% on wide
iteration, 10.2% on mixed iteration, and 8.9% on typed-value conversion.
Taking the first row from a stored worksheet with 169 MB of XML used 80.8%
less CPU. All five paired runs per workload matched counts and checksums.
The CRC32 loop fell from 344 to 42 samples on shared-string open, from 297
to 35 on prefixed-wide iteration, and from 192 to 24 on mixed iteration.
Each of those profiles collected about 1,510 main-thread samples. Subtree
construction was the largest remaining frame on prefixed-wide iteration.

Reading `xml:space` directly from the source event instead of building a
second attribute list reduced median paired CPU by 2.7% on rich shared-string
opening in two comparisons using published dependencies. Ordinary and
prefixed opening, wide iteration, and a repeat of 5,000 mixed opens were
within 0.8%. Tests cover preserved and default spaces, rich runs, foreign
attributes, and duplicate names. The direct scan is applied in XLSX.

Reserving shared-string storage from the root's advisory `uniqueCount`
reduced paired peak RSS by 8–17% in the first comparison of large tables.
In repeat timings, ordinary and rich opens used about 7% more CPU. Combining
the reservation with the direct `xml:space` scan used 2.5% more CPU on
ordinary shared-string opening. The event-fold reservation stayed local.

The applied reservation reads the root from a preview capped at 4 KiB and
uses any count only to size the initial list. The full source fold still
validates the document and reads every entry. With the direct `xml:space`
scan in both builds, peak RSS fell by 16.5% on ordinary shared strings,
15.5% on prefixed shared strings, and 6.6% on rich strings. Median paired CPU
was within 0.7% for all three and for 6,000 mixed opens. All five pairs per
case matched counts. The package passed 121 tests, including missing,
malformed, qualified, and inaccurate count hints.
In a matched macOS sample of 16 prefixed opens, peak physical footprint
fell from 24.6M to 22.8M.

Reading the two common raw cell attribute lists directly (`r` alone and
`r` followed by `t`) reduced paired CPU by 1.4% on prefixed-wide iteration
and 1.0% on wide iteration. Wide collection, mixed iteration, and the
numeric-wide and styles-heavy controls used 0.2–0.7% less CPU. All five
pairs per workload matched counts. The local build passed 615 tests,
including a direct comparison with the general fold over 156 ordered
attribute lists. Combining this shortcut with the SIMD metadata scanner
passed 647 tests with the local CRC32 and DEFLATE overrides.

Reserving temporary XML node storage based on the two previous wide rows
used 0.9% less paired CPU on wide iteration and 1.0% more on prefixed-wide
iteration. Styles-heavy opening used 1.6% more. Counts matched across six
pairs on eight workloads, and the package passed 618 tests, including
checks that child-list capacities stayed exact. The reservation prototype
stayed local.

Checking the known row suffix and reading up to three column bytes directly
stayed within 0.5% paired CPU on numeric-wide, mixed, and wide worksheet
scans and wide collection. The prototype matched every Excel column at four
row widths, along with padded and malformed references. It stayed local.

Reading a one-byte shared-string cache index without a temporary byte list
saved 1.5% CPU on wide collection, 1.2% on prefixed-wide iteration, and
1.0% on mixed iteration. A control with 250,000 distinct shared-string
indexes stayed within 0.2% over five pairs. The fast path matched the
original decoder for all 128 ASCII bytes and was applied to XLSX. Moving it
into the shared XML index decoder saved 1.6% on the distinct-index control
and 1.5% on wide iteration, with a 1.6% CPU increase on entity-heavy input.

Packing up to eight unescaped UTF-8 bytes directly into the writer's output
stayed within 0.4% paired CPU on two creation and three editing workloads.
All five matched runs per workload produced identical archive bytes. The
short-text writer change stayed local.

Reading a cell's sole SpreadsheetML inline-string child directly reduced
median paired CPU time by 3.2% on the short escaped inline-only workbook.
Entity-heavy, mixed, wide, and formula-wide controls stayed within 0.8% over
five pairs each. Counts matched, along with 80 comparisons against the
general child traversal, including whitespace and split-surrogate cases.

Joining decoded inline rich-text runs into an owned string reduced median
paired CPU time by 3.0% for four runs per cell and 2.4% for 16 runs per cell,
over five pairs of five scans. Mixed, plain-text, and wide controls stayed
within 0.6%. All 2,197 differential cases matched, including whitespace,
ignored children, malformed escapes, and surrogate pairs split across runs.
With four runs per cell, UTF-8 validation accounted for 66 of 2,277 samples
after the change, down from 132 of 2,277. The general path copies the first
run into its own string so one contributing run cannot keep the worksheet
buffer alive.

Reusing the source scanner's shortcut for `<tag>` and `<tag/>` in the
subtree parser increased median paired reader CPU time by 0.4–1.7% across
five pairs each for mixed, wide, and prefixed-wide workloads. Workbook
counts matched, and 2,640 start-tag comparisons matched parser results and
diagnostics. The prototype stayed local.

Reusing the opening-tag position found during subtree lookahead saved
0.7–1.1% median paired CPU time on mixed iteration, wide iteration, and
wide collection across five pairs per workload. Prefixed wide iteration
took 0.5% more CPU. Workbook counts matched, and parser checks matched tree
content and error locations. The prototype stayed local.

Reusing the XML subtree builder's parent-frame slots by nesting depth
reduced median paired CPU time by 3.4% on mixed iteration, 4.0% on wide
iteration, 3.1% on prefixed wide iteration, and 3.2% on wide collection.
Five pairs per workload produced identical counts. A separate 12-pair
wide iteration run saved 3.7% CPU, with a median paired peak RSS increase
of 0.09 MiB. The local parser patch also matched 6,500 reference cases for
tree content, callback order, and errors under different parser limits.
The wide follow-up recorded 369 of 2,279 samples in the subtree builder,
which remained the largest single reader cost.
Across five pairs of two full open, read, edit, save, and reopen cycles,
the same patch reduced median paired wall time by 2.0% on the mixed fixture
and 1.5% on both the wide and entity-heavy fixtures. Counts and output archive
bytes matched, and the ZIP members passed CRC verification.
The frame slots can retain callback values until reuse or subtree exit. In a
separate parser stress test, peak RSS was 146.56 MiB with either implementation
and either allocation order. This metric could not distinguish live references
from allocator-retained pages.
Clearing each reusable slot on pop avoids holding callback values past the
close of their element. That variant reduced median paired CPU time by 1.6%
on mixed iteration, 3.3% on wide iteration, 2.6% on prefixed wide iteration,
and 2.4% on wide collection over five pairs. It passed the same 6,500-case
differential and produced the same digests on the allocation stress inputs.
In two-cycle workbook tests, the cleared-slot variant reduced median paired
wall time by 1.6% on mixed, 1.1% on wide, and 0.4% on entity-heavy input, with
byte-identical archives. In 12 repeat pairs of one cycle each, median paired
peak RSS differed by less than 0.02 MiB for both wide and entity-heavy inputs.
The subtree builder still accounted for 419 of 2,280 samples in the
follow-up wide reader profile.

Giving each open XML frame its own child list saved less than 0.7% paired
CPU time across five pairs on mixed, wide, and prefixed-wide workloads.
A callback that inspected the capacity of three children observed spare
slots where the existing parser supplied exactly three. Keeping the existing
layout and bulk-copying into an exact-capacity list increased CPU time by
0.04–0.56% on the same workloads. Both prototypes stayed local.

Resolving a single XML attribute directly changed paired CPU time by less
than 0.4% across five pairs on mixed, wide, prefixed-wide, and numeric-only
wide inputs. Counts and 8,544 differential results, including diagnostic
locations and attribute list capacity, matched. The prototype stayed local.

Reusing one UTF-8 byte list to trim and validate numeric caches reduced
median paired CPU time by 2.5% on numeric-only wide iteration, 1.6% on
formula-wide iteration, 1.4% on wide iteration, and 1.5% on wide collection.
Fractional, mixed, entity-heavy, and prefixed-wide controls used 0.4–0.8%
less CPU. All five pairs per workload reported the same counts. Focused
tests cover XML whitespace, numeric spelling, date styles, and invalid caches.

Visiting row cells and markup-compatibility fallbacks in one traversal
saved less than 0.5% paired CPU time across five pairs per fixture. All
2,197 differential cases matched row content, cell error priority, and
list capacity. The prototype stayed local.

Keeping zero or one raw attribute inline until namespace resolution removed
the intermediate singleton list. Median paired CPU time rose by 1.4–2.0%
on mixed, wide, and prefixed-wide scans over five pairs each. Numeric-only
wide iteration stayed within 0.2%. The parser matched 2,780 lexical and
namespaced differential cases, and workbook counts matched. The prototype
stayed local.

A one-byte QName shortcut increased median paired CPU time by 2.4% on wide
iteration and 1.7% on wide collection over five pairs. Mixed and prefixed
wide iteration stayed within 0.5%. Both parser variants passed 347 tests,
and workbook counts matched. The prototype stayed local.

Keeping the current item in the output list shrank the callback state.
In five paired trials, median paired CPU time fell by 2.9% for plain
shared strings, 1.7% for prefixed XML, and 2.6% for two-run rich text.
The mixed worksheet scan changed by 0.3%. Nine isolated open pairs
showed steady peak RSS. Across twelve paired four-open rich-text trials,
the median paired RSS difference was below 0.01 MiB. Direct samples in the
namespace fold fell from 439 of 2,301 to 411 of 2,287.

For seven scans of 4,096 rows with roughly 2 KiB of inline text and two
Excel escapes per cell, copying plain byte runs in bulk reduced median wall
time from 0.485 s to 0.391 s over five alternating trials. The short escaped
and long unescaped controls stayed within 2% of their original CPU times.

On the long-text fixtures, a local XML parser patch continues past ordinary
Unicode bytes after the ASCII scan first encounters them in validated UTF-8.
It keeps markup, controls, and potential U+FFFE/U+FFFF on the checked path.
Across five paired trials, median paired CPU time fell by 18.9% for long text
with Excel escapes and 19.9% for plain long text. Short escaped text improved
by 1.4%. The entity-heavy, mixed, and wide controls were within 0.5%, and all
benchmark counts matched. The scanner matched 1,602 differential comparisons
covering text, markup boundaries, and invalid characters and byte sequences.
In follow-up profiles, text scanning fell from 363 of 1,870 samples to 60 of
1,464 on the escaped fixture, and from 351 of 1,769 to 41 of 1,336 on the
plain fixture. ZIP checksumming and inflation took the most samples afterward.

Using the same validated byte class in the source scanner used for edits
reduced median paired wall time by another 6.9% over five pairs of four
full workbook cycles on long escaped text. Mixed, wide, and entity-heavy
cycles stayed within 0.5%. Counts and archive bytes matched, and all
3,468 scanner comparisons matched the original text or diagnostic. The
source text scanner fell from 54 of 783 samples to 20 of 2,277 in the
follow-up lifecycle profile.

An experimental string-native decoder for long Excel escapes saved 2.5–3.4%
CPU on sparse escaped text over five pairs. On long text with 185 escaped
scalars per cell it used 2.8 times as much CPU. The prototype stayed local.

Changing only the worksheet ZIP method from Deflated to Stored reduced
median paired CPU time by 1.3% on long escaped text and 3.5% on plain long
text, across five pairs of 12 scans. The worksheet XML bytes matched exactly.
In the long escaped profile, CRC32 accounted for 337 of 2,102 deflated
samples and 340 of 2,047 stored samples. Inflation accounted for 73 samples
in the deflated run.

In six interleaved trials on the current local reader, slicing-by-32 CRC32
reduced median paired CPU time by 4.3% on stored escaped text, 4.4% on
deflated escaped text, 4.1% on deflated plain text, and 16.8% on the large
stored first-row read. The wide and tiny controls stayed within 0.3%.
The two-state variant kept the 16 KiB table and saved 1.3–2.1% on long text
and 4.8% on the first-row read. Counts matched across all three builds.
The 32 KiB variant matched zlib on 1,024 inputs checked both one-shot and
in chunks. CRC samples fell from 337 of 2,102 to 250 of 2,070 in the
deflated escaped profile, and from 340 of 2,047 to 255 of 1,941 in the
stored profile. These timings come from Apple silicon.
With the same reader and archive code, slicing-by-32 reduced median paired
wall time by 5.8% across five pairs of four full open, read, edit, save, and
reopen cycles on the long escaped-text workbook. Mixed and wide cycles
stayed within 0.4%, and entity-heavy cycles saved 0.7% across five pairs of
two cycles each. Counts and archive bytes matched for every pair.

Roc's built-in UTF-16 decoder reduced median CPU time by 18.8% to 20.8%
across two scans of 50,000-row worksheets in both byte orders, with both
ASCII and mixed Unicode cell text. The UTF-8 control stayed within 0.1%.
The little-endian ASCII profile showed 478 samples in the original decoder
and 12 in the built-in, with the same 35.6 MiB sampled peak footprint.

To isolate inflation, a second fixture was written with identical workbook
parts and with its 17 MB shared-string XML either stored or deflated. It has
16,384 distinct 1 KiB strings. With the local CRC32 override, five paired
trials of six opens took 0.161 s of median user CPU time for the stored
fixture and 0.430 s for the deflated one. Inflation accounted for 783 of
1,320 samples on the deflated fixture. A literal-write batching experiment
preserved output bytes and changed median CPU time by less than 1% on both
this fixture and the ordinary mixed scan.

## Direct worksheet XML and parser upgrades

Five alternating trials on Apple silicon with Roc 0.1.0-RC2 compared
commit `0347d0c` with the parser upgrade, cell decoding changes and direct
worksheet writer. Times are medians measured without the sampler.

| Workload | Baseline wall time | Optimized wall time |
| --- | ---: | ---: |
| Mixed, iterate three times | 1.414 s | 1.223 s |
| Mixed, collect three times | 1.452 s | 1.251 s |
| Wide, iterate three times | 1.003 s | 0.839 s |
| Wide, collect three times | 1.022 s | 0.850 s |
| Shared strings, open six times | 1.042 s | 0.957 s |
| Shared strings, iterate three times | 2.477 s | 2.194 s |
| Create 50,000 rows | 0.447 s | 0.153 s |
| Edit and serialize the mixed fixture twice | 1.855 s | 1.349 s |

The reader produced identical row and cell totals. The large sampled
writer and edit runs also produced byte-identical archives. In the
follow-up profiles, XML tokenization and CRC32 accounted for the largest
reader stacks. About three quarters of the create samples were inside ZIP
entry writing, including compression and CRC32.

The roc-parser 7.0.0 source was also tested with the same XLSX changes.
Five alternating trials gave these medians.

| Workload | roc-parser 6.0.0 | roc-parser 7.0.0 source |
| --- | ---: | ---: |
| Mixed, iterate three times | 1.249 s | 1.215 s |
| Wide, iterate three times | 0.834 s | 0.803 s |
| Wide with prefixed tags, iterate three times | 0.919 s | 0.914 s |
| Shared strings, open six times | 0.959 s | 0.936 s |
| Edit and serialize the mixed fixture twice | 1.308 s | 1.289 s |

Both columns use the faster edit-metadata index path. The reader and edit
benchmarks built with the published 7.0.0 bundle emitted the same machine code
as the source builds used for these trials.

The published build matched all benchmark counts and produced byte-identical
create and edit archives. User CPU time fell in all eight cases during the
published rerun. Wide collection took longer in elapsed time during that
high-load run. In five follow-up pairs, its median wall time fell from
1.293 s to 1.046 s and peak RSS went from 95.9 MiB to 105.3 MiB.

With a local override for the upstream CRC32 patch alongside roc-parser
7.0.0, six shared-string opens took 0.778 s versus 0.935 s with the
released CRC32 dependency in three paired trials. CRC32's share of samples
fell from about 20% to 5%.
[CRC32 draft PR](https://github.com/niclas-ahden/roc-crc32/pull/1)
The PR includes a roc-fuzz target that checks the streaming and one-shot
checksums against an independent bitwise model. A campaign on the
slicing-by-16 PR head accepted 4,742 of 5,000 attempts and reached all ten
coverage goals without a finding.

On the 32-sheet writer with 15,000 data rows per sheet, the same local
override reduced median wall time from 2.408 s to 1.745 s over five
alternating trials. The output was byte-identical. CRC32 fell from 580 of
1,559 samples to 126 of 1,248, leaving DEFLATE as the largest stack.

A fresh published-dependency sample of 32 sheets with 25,000 data rows
attributed 701 of 1,520 main-thread samples to the CRC32 byte loop and 560
to DEFLATE. The wide iteration sample showed 280 of 1,519 samples in
the XML subtree reader. The shared-string open sample showed
336 of 1,518 samples at ZIP's CRC32 check and 306 at the namespaced XML
fold. The generated workbook passed an independent ZIP CRC check.

On the published build after the worksheet-index and boolean-cache
changes, the XML subtree builder accounted for 287 of 1,521 direct
samples on wide iteration and 227 of 1,519 on mixed iteration. Its
hot instructions handled list ownership and parser state. Direct
samples in the inlined XLSX row and cell decoder were 77 and 44,
respectively. The runs read 5,242,880 wide cells and 3,500,000 mixed
cells. In the shared-string open profile, the lexical source scanner,
ZIP CRC loop, and namespace adapter accounted for 355, 348, and 279
of 1,521 direct samples. The XLSX shared-string callback accounted for
121 samples. All three drivers completed with the expected counts.

Using published namespace-aware events to decode an ordinary scalar row
without a subtree raised wide-iteration CPU by 52.9–61.3%. Mixed values
used 55.3% more CPU after replaying rows with unsupported shapes.
Formula-wide iteration stayed within 0.4%. All 133 tests passed,
including accepting ordinary scalar rows and matching the stock reader's
results, capacities, and error order. In matched runs reading 5,242,880
numeric cells, direct samples in reported reference-count routines rose
from 248 of 1,676 to 469 of 1,672. The event path stayed local.

Returning a formula and its decoded cache directly and specializing a
single cell-reference attribute each stayed within 0.6% across five
reader controls. Returning an attribute-free formula before decoding its
metadata stayed within 0.8% across three controls. Copying the validated
numeric spelling directly when writing edited rows stayed within 0.5%
across four edit fixtures. The timed edited outputs matched byte for byte
and passed independent CRC checks. These trials stayed local.

An eager collection trial using the published namespace-aware source fold
raised CPU time by 27.0–33.4% across three wide fixtures and by 72.8–87.6%
on the mixed and formula fixtures. The fold scans the document before
falling back to the stock collector on unsupported rows. All 134 package
tests passed. The trial stayed local.

A separate published lexical fold rejected unsupported grammar as soon as
it reached it. Eager collection used 7.9% less CPU on numeric-wide and
9.9% less on wide. Prefixed-wide, formula-wide, and mixed controls stayed
within 1.4%. Adding one formula to the last cell of the numeric-wide sheet
raised CPU by 83.7% and peak RSS from 93.8 MiB to 130.9 MiB. The collector
replayed the full worksheet after the late rejection. All 134 package
tests passed and all paired scan counts matched. This trial stayed local.

Reapplying the prepared subtree reader to the current XLSX code with a
local roc-parser override reduced CPU time by 42.5–49.8% on four wide
iteration fixtures and 29.8% on mixed typed values. Shared-string open
used 7.4% less CPU. Wide collection used 48.7% less CPU, with peak RSS
rising from 104.3 MiB to 127.5 MiB. The build used the published ZIP and
CRC32 dependencies. All 488 package and dependency tests and all 11
workbook and LibreOffice checks passed. The prepared reader requires the
local parser API.

The prepared build's follow-up samples matched the published run counts.
The ZIP CRC loop led wide and mixed iteration with 288 of 1,678 and 206
of 1,669 direct samples. The prepared subtree builder followed with 278
and 186, and lexical start-tag parsing accounted for 165 and 122. During
shared-string open, the lexical source fold and ZIP CRC loop accounted
for 416 and 391 of 1,669 direct samples.

Adding CRC32 draft head `8570996` to that exact prepared reader reduced
paired CPU by 14.3% on wide iteration, 11.5% on mixed typed values, and
19.6% on shared-string open. Reading the first row of a stored 169 MB
worksheet used 79.5% less CPU, from 0.543 s to 0.112 s, at the same
324.4 MiB peak RSS. All six paired runs per workload produced the same
counts and typed checksums. This build used the published ZIP dependency
with local XML and CRC32 source overrides.

The combined build passed 488 package and dependency tests and all 11
workbook and LibreOffice checks. With identical counts in follow-up
samples, the prepared subtree builder led wide and mixed scans with
343 of 1,652 and 220 of 1,654 direct samples. Start-tag lexing took 196
and 121, respectively. The ZIP extraction frame included both slicing-
by-16 CRC and inflation, so its 70 wide and 57 mixed direct samples are
upper bounds for CRC. Shared-string opening was led by the lexical source
fold and namespace event adapter at 593 and 285 of 1,659 direct samples.
The ZIP extraction frame took 70 samples in that profile.

The prepared parser was staged as a local commit series on roc-parser
7.0.0 (`23e44a4`), with projection, validated tag ranges, and the
attribute-free source path in separate commits. The staged package matched
the benchmarked source byte for byte, passed all 3,153 parser tests, and
passed the formatter check for the two changed modules.

On the prepared parser with draft CRC32, recognizing adjacent `=` and
quote bytes in attribute syntax used 4.2% less paired CPU on the wide
fixture and 2.0% less on styles-heavy opening. Prefixed-wide and mixed
typed values were within 1.2%. Moving the sole child out of its staging
slot during a nested element close used 2.5–2.9% less CPU on wide and
prefixed iteration and wide collection. Mixed and formula controls stayed
within 0.5%. Each build passed 488 integrated tests and matched the six
paired runs per workload.

Routing ordinary start and end tags before the lexical fold's checks for
special markup used 15.2% less paired CPU on plain shared-string opening,
12.7% less on prefixed XML, and 10.3% less on rich text. Mixed typed
values and styles-heavy opening stayed within 0.9%. The probe passed 488
integrated tests and an exact 16,464-case parser differential, including
event spans, limits, malformed XML, and callback rejection locations.
Dispatch alone kept wide, prefixed-wide, and formula-wide iteration
within 1.5% of the baseline across six additional pairs each.

Follow-up sampling with dispatch alone reproduced every scan count. The
lexical fold fell from 593 of 1,659 direct samples to 379 of 1,497 during
shared-string opening. The namespace event adapter accounted for 291 of
the latter samples. The prepared subtree builder still led wide and mixed
iteration, at 300 of 1,494 and 193 of 1,490. The committed parser series
passed all 3,153 parser tests and all 11 workbook and LibreOffice checks.

Applying only the source dispatch change to roc-parser 7.0.0, with
published ZIP and CRC32 and the current XLSX reader, reduced paired CPU
by 8.7% on plain shared strings, 7.5% on prefixed XML, and 8.8% on rich
text. Wide iteration used 2.0% less CPU. Styles-heavy opening and
formula-wide iteration used 2.6% and 2.0% more, respectively, and mixed
typed values stayed within 0.8%. Counts and typed checksums matched across
six pairs per fixture. In a repeat of the two slower controls, styles-heavy
opening used 1.4% more CPU and formula-wide iteration used 0.4% more. The
standalone parser commit is `3f10a21`.

With published ZIP and CRC32, matched follow-up samples put the lexical
fold at 233 of 1,508 shared-string samples, down from 355 of 1,521. The
namespace event adapter and ZIP extraction accounted for 328 and 372
samples, respectively. Wide and mixed profiles still had subtree
construction as their largest routine. All scan counts matched. The
standalone parser passed 3,142 parser tests, 477 integrated tests, and
all 11 workbook and LibreOffice checks.

Routing in-element text ahead of the markup tests passed 488 integrated
tests and 22,344 exact scanner comparisons. Paired CPU fell 2.9% on
plain shared-string opening and 2.4% on mixed typed values. It rose 2.5%
on prefixed shared strings and 1.6% on rich text. The probe stayed local.

Boxing namespace binding state reduced the event adapter's state record
by 32 bytes. Plain, prefixed, and rich shared-string opening used 6.0–6.6%
more paired CPU. Mixed and styles-heavy controls stayed within 1.3%.
The probe passed 488 integrated tests and 2,640 namespace-event
comparisons. It stayed local.

Keeping the immutable root frame out of mutable subtree parent slots
stayed within 1.1% of the post-dispatch baseline across five worksheet
fixtures. All 488 tests and paired result checks passed. The probe
stayed local.

Materializing validated one-byte XML names from constant strings used
3.3% less paired CPU on wide iteration and 3.1% less on formula-wide
iteration. Prefixed-wide, mixed, and all three shared-string controls
stayed within 0.6%. All 489 integrated tests passed, including a
comparison across all 128 ASCII bytes. The local parser commit `67d81b6`
passed all 3,154 parser tests and all 11 workbook and LibreOffice checks.

The formatted parser commit emitted identical optimized machine code to
the timed probe. Follow-up sampling with matched counts showed direct
string capacity-release samples fall from 47 to 33 on wide iteration and
36 to 18 on mixed iteration. Start-tag lexing fell from 174 to 152 and
113 to 93, respectively. The subtree builder still led row scans.

Combining all three probes used 11.4–11.5% less paired CPU on plain
and rich shared-string opening and 2.6% less on prefixed-wide iteration.
Formula-wide iteration used 3.3% more CPU. The combined build passed 488
tests and matched all benchmark counts. The source dispatch change was
added to the local parser series. The other two probes stayed separate.

Looking up format index zero once per row and reusing the result
stayed within 1.0% of published-build CPU across five worksheet fixtures.
The probe passed 132 tests and matched the paired scan results. It stayed
local.

Classifying declarations and qualified attributes in one pass in the
prepared parser stayed within 0.8% of its baseline across five fixtures.
The prepared build passed 489 tests, including 273 attribute classifier
comparisons, and matched the paired scan results. The probe stayed local.

Caching proof of a stable default namespace in the shared-string callback
kept plain, prefixed, and rich-text opening within 1.0%. The paired medians
rose 3.3% on styles-heavy opening and 4.1% on mixed typed values, with
variation across pairs. All 133 tests and paired result checks passed.
The probe stayed local.

In five matched trials of 32 sheets with 12,500 data rows, published roc-zip
RC5 took 1.025 s median CPU and published RC6 took 1.024 s. Wide iteration
and shared-string open changed by less than 1%. RC6 updates DEFLATE to RC2
for Gzip support. The current CRC32 draft on RC5 brought the writer to
0.622 s, a 39.4% paired reduction. Every writer trial produced the same
archive bytes and passed CRC verification. The package still uses RC5.
[roc-zip RC6 release notes](https://github.com/lukewilliamboswell/roc-zip/releases/tag/0.3.0-rc6)

A DEFLATE RC2 prototype starts match extension after bytes already verified
by adjacent prefix and tail checks. Paired CPU time fell by 3.0–3.3% on raw
mixed and wide worksheet XML and 9.6% on the long-text fixture. The one- and
32-sheet writer benchmarks were within 0.4% of baseline. The 284 raw stream
comparisons were byte-identical and passed independent zlib decompression.
The prototype stayed local.

Packing shared-string text depth, whitespace preservation, and the wrong-root
marker into the existing scope passed 4,752 differential inputs. Shared-open
CPU fell by 1.2% on the prefixed fixture, and the plain, rich-text, and mixed
controls were within 0.5%. The state layout experiment stayed local.

Saving namespace restore points only when an element added bindings
reduced paired CPU by 0.6–0.7% on plain, prefixed, and rich shared-string
opens. The mixed lifecycle, wide iteration, and styles-heavy controls
changed by at most 0.4%. All 144 old/new event and diagnostic comparisons
passed. The sparse stack experiment stayed local.

### Combined dependency build

The staged XML reader, CRC32 draft, and two DEFLATE changes were built
together with published roc-zip RC6. Five matched pairs against the current
published build with the same benchmark drivers gave these median paired
CPU reductions.

| Workload | Paired CPU reduction |
| --- | ---: |
| Prefixed-wide iteration | 57.1% |
| Wide iteration | 52.5% |
| Mixed iteration | 36.7% |
| Plain, prefixed, and rich shared-string open | 17.5–25.7% |
| Create 32 sheets of 12,500 data rows | 46.0% |
| Mixed open, read, edit, save, and reopen | 31.5% |
| Wide open, read, edit, save, and reopen | 37.0% |

The many-entry workbook edit cycle stayed within 0.3%. Reader counts
matched, and every written archive matched byte for byte and passed an
independent ZIP CRC check. All 480 package and dependency tests and the
workbook and LibreOffice oracles passed. These numbers use local source
overrides.

After combining the fixes, the largest writer routine was DEFLATE at 778
of 1,513 main-thread samples. The projected subtree builder was largest in
prefixed-wide iteration at 341 of 1,518. The shared-string lexer and source
fold contributed 476 and 242 of 1,522 samples, respectively.

Indexing the selected row children directly reduced paired CPU by 0.7–2.0%
across six reader workloads with published dependencies. The same loop on
the projected reader reduced CPU by 2.4–4.5%. All row and cell counts matched.
The projected version also passed 2,197 comparisons of row values,
diagnostics, and output capacity.

The indexed ZIP prototype reduced the many-entry edit cycle's CPU by a
further 47.2% on top of the combined build. Mixed and wide cycles changed by
less than 0.1%. Compared with the current published ZIP path, many-entry
bulk and chunked repacks used 82.0% and 71.2% less CPU. The prototype passed
653 package and dependency tests. Bulk and streamed copies matched on both
the 32,774-entry archive and the 65,536-entry ZIP64 archive, and independent
ZIP CRC checks and the workbook and LibreOffice oracles passed. Follow-up
sampling of the many-entry edit cycle showed archive open and path indexing
as the largest routine, with 447 of 1,516 main-thread samples. The indexed
ZIP APIs remain a local override.
