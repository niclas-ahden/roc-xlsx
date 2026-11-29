# XLSX benchmarks

Run these commands from the repository root with Roc and Python 3 on your
PATH. Use the same fixture, iteration count, Roc compiler, and optimization
level when comparing builds.

## Read a worksheet

```sh
python3 examples/bench/make_fixture.py /tmp/xlsx-workload.xlsx --rows 50000
roc build --opt=speed --output=/tmp/xlsx-bench examples/bench/main.roc
/tmp/xlsx-bench /tmp/xlsx-workload.xlsx iterate 5
/tmp/xlsx-bench /tmp/xlsx-workload.xlsx collect 5
```

Each scan command should report 250,000 rows, 1,250,000 cells, and a
row-number sum of 6,250,125,000.

| Mode | Work measured |
| --- | --- |
| `iterate` | Stream rows and accumulate counts without retaining them. |
| `collect` | Materialize and count all rows. |
| `first` | Consume the first row and drop the iterator. |
| `values` | Stream rows and accumulate numeric and date checksums. |
| `open` | Reopen the archive on each iteration without scanning worksheet rows. |

The fixture generator defaults to `mixed`. Use `--shape wide` for 1,024
cells per row, `shared` for a large shared-string table, `sparse` for an
early-stop workload, `values` for typed cells, or `formats` for custom
number formats. Pass `--rows` to override a shape’s default.
Run `python3 examples/bench/make_fixture.py --help` for all options.

## Write a workbook

```sh
roc build --opt=speed --output=/tmp/xlsx-write-bench examples/bench/write.roc
/tmp/xlsx-write-bench 50000 /tmp/xlsx-write-workload.xlsx
/tmp/xlsx-write-bench 12500 /tmp/xlsx-many-sheets.xlsx 32
```

The writer generates five inline-string cells per data row and a header for
each sheet. The optional last argument sets the number of sheets, and the
data row count is per sheet.

## Edit or repack a workbook

```sh
roc build --opt=speed --output=/tmp/xlsx-edit-bench examples/bench/edit.roc
roc build --opt=speed --output=/tmp/xlsx-lifecycle-bench examples/bench/lifecycle.roc
roc build --opt=speed --output=/tmp/xlsx-repack-bench examples/bench/repack.roc
roc build --opt=speed --output=/tmp/xlsx-repack-prefix examples/bench/repack_prefix.roc

/tmp/xlsx-edit-bench /tmp/xlsx-workload.xlsx 5 /tmp/xlsx-edited.xlsx
/tmp/xlsx-lifecycle-bench /tmp/xlsx-workload.xlsx 5 /tmp/xlsx-lifecycle.xlsx

python3 examples/bench/make_fixture.py /tmp/xlsx-many-parts.xlsx --rows 3 --empty-parts 32768
/tmp/xlsx-repack-bench /tmp/xlsx-many-parts.xlsx 10 /tmp/xlsx-repacked.xlsx whole
/tmp/xlsx-repack-bench /tmp/xlsx-many-parts.xlsx 10 /dev/null chunks
/tmp/xlsx-repack-bench /tmp/xlsx-many-parts.xlsx 1 /tmp/xlsx-streamed.xlsx save-chunks
/tmp/xlsx-repack-prefix /tmp/xlsx-many-parts.xlsx 10 4096
```

The edit benchmark changes one cell and repeatedly serializes the edited
workbook. The lifecycle benchmark opens, reads, edits, saves, and verifies the
workbook on every iteration.

For repacking, `whole` serializes the workbook and saves the last result.
`chunks` traverses every chunk without saving, `first` stops after one
chunk, and `save-chunks` writes the chunks to disk. The prefix benchmark
takes a maximum number of chunks per iteration. Use `--opaque-mib 96` when
generating a fixture to measure repacking a large stored binary part.

## Measure time and memory

Use `/usr/bin/time -l` on macOS or `/usr/bin/time -v` on Linux with an
unprofiled benchmark command. Compare counts and checksums across builds.
Use `unzip -t` to verify saved workbooks and `cmp` to check byte parity
when the outputs are expected to match.

On macOS, the profiling script builds and signs the reader, records a stack
sample, and checks the result counts. Give each run a new output directory.
The last numeric argument is the sampling duration in seconds.

```sh
examples/bench/profile.sh /tmp/xlsx-iterate-profile iterate 50000 12 3
examples/bench/profile.sh /tmp/xlsx-wide-profile iterate 256 12 3 wide
```

The output directory contains `sample.txt` and `counts.txt`. Increase the
iteration count if the benchmark finishes before sampling starts.
