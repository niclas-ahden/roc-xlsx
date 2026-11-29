## Stream an existing XLSX to a new ZIP package with bounded buffering.
## Run with `roc examples/repackage/main.roc input.xlsx output.xlsx`.
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	xlsx: "../../package/main.roc",
}

import cli.File
import cli.OsStr
import cli.Path
import cli.Stderr
import xlsx.Xlsx

main! : List(OsStr) => Try({}, _)
main! = |args| {
	{ input, output } = match args {
		[from, to] => { input: Path.from_os_str(from), output: Path.from_os_str(to) }
		_ => {
			Stderr.line!("Usage: repackage INPUT.xlsx OUTPUT.xlsx")?
			return Err(Usage)
		}
	}
	workbook = Xlsx.open(Path.read_bytes!(input)?, {})?
	File.with_writer!(
		output,
		Truncate,
		{},
		|file| {
			# Combine small chunks before crossing the hosted writer boundary.
			# Pass large chunks directly to the buffered file writer.
			batch_size = 16_384.U64
			var $pending = []
			for chunk in workbook.chunks() {
				size = chunk.len()
				if size >= batch_size {
					if !$pending.is_empty() {
						file.write_bytes!($pending)?
						$pending = $pending.clear()
					}
					file.write_bytes!(chunk)?
				} else {
					if $pending.capacity() == 0 {
						$pending = List.with_capacity(2 * batch_size)
					}
					$pending = $pending.append_sublist(chunk, { start: 0, len: size })
					if $pending.len() >= batch_size {
						file.write_bytes!($pending)?
						$pending = $pending.clear()
					}
				}
			}
			if !$pending.is_empty() {
				file.write_bytes!($pending)?
			}
			Ok({})
		},
	)
}
