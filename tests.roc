#!/usr/bin/env roc
## Run package expects, the fuzz targets' smoke run, the writer integration
## tests, and the independent workbook snapshots and archive round-trip
## oracles. The flake's dev shell
## provides the external tools. On Linux it also includes LibreOffice.
##
##     nix develop -c ./tests.roc
app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import pf.Cmd
import pf.OsStr
import pf.Stdout

main! = |_| {
	Stdout.line!("== unit tests")?
	run!("roc", ["test", "package/main.roc"])?

	Stdout.line!("== fuzz targets: searches, proofs, examples and a short exploration")?
	run!("roc", ["fuzz/smoke.roc"])?

	Stdout.line!("== integration tests against a real ZIP reader")?
	run!("roc", ["tests/integration_test.roc"])?

	Stdout.line!("== workbook and round-trip oracles")?
	python = if (Cmd.check_available!("python3")) "python3" else "python"
	args = if (Cmd.check_available!("soffice")) ["oracle/check.py", "--soffice", "soffice"] else ["oracle/check.py"]
	run!(python, args)
}

# Run a command with inherited stdio, failing the script on a nonzero exit.
run! : Str, List(Str) => Try({}, [Exit(I32)])
run! = |program, arguments| {
	Cmd.call!(OsStr.from_str(program), arguments.map(OsStr.from_str)) ? |_| Exit(1)
	Ok({})
}
