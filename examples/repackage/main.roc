## Write an existing XLSX to a new ZIP package, one entry at a time.
## Run with `roc examples/repackage/main.roc input.xlsx output.xlsx`.
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	xlsx: "../../package/main.roc",
}

import cli.File
import cli.OsStr
import cli.Path
import cli.Stderr
import xlsx.Archive

main! : List(OsStr) => Try({}, _)
main! = |args| {
	{ input, output } = match args {
		[from, to] => { input: Path.from_os_str(from), output: Path.from_os_str(to) }
		_ => {
			Stderr.line!("Usage: repackage INPUT.xlsx OUTPUT.xlsx")?
			return Err(Usage)
		}
	}
	source = Archive.open(Path.read_bytes!(input)?)?
	File.with_writer!(
		output,
		Truncate,
		{},
		|file| {
			var $writer = Archive.writer(source)
			while Bool.True {
				match Archive.next($writer)? {
					Chunk(chunk) => {
						file.write_bytes!(chunk.bytes)?
						$writer = chunk.writer
					}
					Finished(directory) => return file.write_bytes!(directory)
				}
			}
		},
	)
}
