# Worksheet reader benchmark

The benchmark opens a workbook once and scans its first worksheet repeatedly.
Both modes report the row count, cell count, and sum of row numbers. The
iterate mode loops over `sheet.rows()` and keeps only the running totals. The collect mode materializes a complete
worksheet in each scan and folds over it to compute the same totals. The
open mode opens the same archive bytes on every iteration and reports the
number of workbooks and sheets without scanning worksheet rows.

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

For peak resident memory, run both unprofiled modes with the same fixture and
one scan. Use `/usr/bin/time -l` on macOS or `/usr/bin/time -v` on Linux.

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
