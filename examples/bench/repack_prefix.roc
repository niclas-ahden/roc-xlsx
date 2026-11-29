## Measure callers that stop after a fixed number of archive chunks.
app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	xlsx: "../../package/main.roc",
}

import pf.OsStr
import pf.Path
import pf.Stdout
import xlsx.Xlsx

main! = |args| {
	(file, repeats, limit) = match args {
		[input, count, chunks] => (Path.from_os_str(input), OsStr.display(count), OsStr.display(chunks))
		_ => return Err(BadArguments)
	}
	runs = U32.from_str(repeats) ? |_| BadArguments
	prefix = U64.from_str(limit) ? |_| BadArguments
	if runs == 0 or prefix == 0 {
		return Err(BadArguments)
	}
	workbook = Xlsx.open(Path.read_bytes!(file)?, {})?
	var $at = 0.U32
	var $bytes = 0.U64
	var $chunks = 0.U64
	while $at < runs {
		var $seen = 0.U64
		for chunk in workbook.chunks() {
			$bytes = $bytes + chunk.len()
			$seen = $seen + 1
			if $seen == prefix {
				break
			}
		}
		$chunks = $chunks + $seen
		$at = $at + 1
	}
	Stdout.line!("${runs.to_str()} copies, ${$bytes.to_str()} bytes serialized, ${$chunks.to_str()} chunks")
}
