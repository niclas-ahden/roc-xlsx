## Repeatedly serialize an open workbook and save the final archive.
app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	xlsx: "../../package/main.roc",
}

import pf.File
import pf.OsStr
import pf.Path
import pf.Stderr
import pf.Stdout
import xlsx.Xlsx

main! = |args| {
	(input, count, output, mode) = match args {
		[file, runs, out] => (Path.from_os_str(file), OsStr.display(runs), Path.from_os_str(out), "whole")
		[file, runs, out, selection] => (Path.from_os_str(file), OsStr.display(runs), Path.from_os_str(out), OsStr.display(selection))
		_ => {
			Stderr.line!("Usage: xlsx-repack-bench INPUT.xlsx ITERATIONS OUTPUT.xlsx [whole|chunks|first|save-chunks]")?
			return Err(BadArguments)
		}
	}
	runs = U32.from_str(count) ? |_| BadIterations
	if runs == 0 {
		return Err(BadIterations)
	}
	workbook = Xlsx.open(Path.read_bytes!(input)?, {})?
	if mode == "save-chunks" {
		File.with_writer!(
			output,
			Truncate,
			{},
			|writer| {
				for chunk in workbook.chunks() {
					writer.write_bytes!(chunk)?
				}
				Ok({})
			},
		)?
		return Stdout.line!("Chunk sequence saved")
	}
	if mode == "chunks" or mode == "first" {
		var $at = 0.U32
		var $total = 0.U64
		var $chunks = 0.U64
		while $at < runs {
			for chunk in workbook.chunks() {
				$total = $total + chunk.len()
				$chunks = $chunks + 1
				if mode == "first" {
					break
				}
			}
			$at = $at + 1
		}
		return Stdout.line!("${runs.to_str()} copies, ${$total.to_str()} bytes serialized, ${$chunks.to_str()} chunks")
	}
	if mode != "whole" {
		return Err(BadArguments)
	}
	var $at = 0.U32
	var $total = 0.U64
	while $at < runs {
		saved = workbook.to_bytes()
		$total = $total + saved.len()
		$at = $at + 1
		if $at == runs {
			Path.write_bytes!(output, saved)?
		}
	}
	Stdout.line!("${runs.to_str()} copies, ${$total.to_str()} bytes serialized")
}
