# Worksheet reader benchmark

The benchmark opens a workbook once and scans its first worksheet repeatedly.
Both modes report the row count, cell count, and sum of row numbers. The fold
mode keeps only the running totals. The collect mode materializes a complete
worksheet in each scan and folds over it to compute the same totals.

From the repository root, generate a workbook and build the optimized example.

```sh
python3 examples/bench/make_fixture.py /tmp/xlsx-workload.xlsx --rows 50000
roc build --opt=speed --debug --output=/tmp/xlsx-bench examples/bench/main.roc
/tmp/xlsx-bench /tmp/xlsx-workload.xlsx fold 5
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
examples/bench/profile.sh /tmp/xlsx-fold-profile fold 50000 12 3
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
