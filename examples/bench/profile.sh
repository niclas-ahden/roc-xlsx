#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 5 ]]; then
  echo "Usage: $0 <new-output-directory> [fold|collect] [rows] [iterations] [seconds]" >&2
  exit 2
fi

case "$(uname -s)" in
  Darwin) ;;
  *)
    echo "This script requires macOS sample. Build the benchmark directly to profile on other systems." >&2
    exit 2
    ;;
esac

example_dir=$(cd "$(dirname "$0")" && pwd)
mode=${2:-fold}
rows=${3:-50000}
iterations=${4:-200}
seconds=${5:-3}

case "$mode" in
  fold|collect) ;;
  *) echo "Mode must be fold or collect." >&2; exit 2 ;;
esac

for count in "$rows" "$iterations" "$seconds"; do
  if [[ ! $count =~ ^[1-9][0-9]*$ ]]; then
    echo "Rows, iterations, and sample duration must be positive integers." >&2
    exit 2
  fi
done

mkdir "$1"
output_dir=$(cd "$1" && pwd)
binary="$output_dir/bench"
fixture="$output_dir/workload.xlsx"
profile="$output_dir/sample.txt"

python3 "$example_dir/make_fixture.py" "$fixture" --rows "$rows"
roc build --opt=speed --debug --output="$binary" "$example_dir/main.roc"

# Permit sample to attach to this local, ad-hoc signed benchmark binary.
cat > "$output_dir/sample-entitlements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>com.apple.security.get-task-allow</key>
  <true/>
</dict>
</plist>
PLIST
codesign --force --sign - --entitlements "$output_dir/sample-entitlements.plist" "$binary"

"$binary" "$fixture" "$mode" "$iterations" > "$output_dir/counts.txt" &
target=$!
trap 'kill "$target" 2>/dev/null || true' EXIT
sample "$target" "$seconds" 1 -mayDie -file "$profile"
if ! wait "$target"; then
  trap - EXIT
  exit 1
fi
trap - EXIT

python3 - "$output_dir/counts.txt" "$rows" "$iterations" <<'PY'
import sys
from pathlib import Path

counts_path, rows_arg, iterations_arg = sys.argv[1:]
rows = int(rows_arg)
iterations = int(iterations_arg)
row_sum = rows * (rows + 1) // 2
expected = (
    f"{rows * iterations} rows, {5 * rows * iterations} cells, "
    f"row-number sum {row_sum * iterations} ({iterations} scans)"
)
observed = Path(counts_path).read_text().strip()
if observed != expected:
    sys.exit(f"Unexpected benchmark counts: {observed!r}; expected {expected!r}")
print(observed)
PY
echo "Sample report: $profile"
