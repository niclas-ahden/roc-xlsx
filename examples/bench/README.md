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
examples/bench/profile.sh /tmp/xlsx-fold-profile fold 50000 200 3
examples/bench/profile.sh /tmp/xlsx-collect-profile collect 50000 200 3
```

The last argument is the sampling duration in seconds. Increase the scan count
if the run finishes before the sampler collects enough stacks. The script
checks the expected counts after the benchmark completes. The raw stack report
is in `sample.txt`.

For peak resident memory, run both unprofiled modes with the same fixture and
one scan. Use `/usr/bin/time -l` on macOS or `/usr/bin/time -v` on Linux.
