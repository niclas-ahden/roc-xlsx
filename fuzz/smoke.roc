#!/usr/bin/env roc
## The smoke run of every fuzz target: its `roc test` search and proofs,
## then build it, run its declared examples with their allocation ceilings,
## and explore for at most one second and 64 inputs, so the target keeps
## building and exercising its property. Campaigns are run by hand.
##
##     roc fuzz/smoke.roc
##
## A target is `fuzz/<name>/main.roc`. Executables, corpora and reports go
## under `.roc-fuzz/`. A failed search, build or example, an exceeded
## ceiling, a finding or an unreached goal fails the run. Targets keep no
## baseline files; roc-fuzz reports them as unbaselined, which is expected.
## Builds run at once, with their output printed when each ends.
##
## roc-fuzz supports Apple Silicon macOS and x86-64 Linux; on any other host
## this prints why it is skipped and passes.
app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import pf.Cmd
import pf.OsStr
import pf.Path
import pf.Stderr
import pf.Stdout
import pf.System

main! = |_args| {
	host = System.target!()
	supported = match (host.os(), host.arch()) {
		(MacOS(_), Arm64) | (Linux(_), X64) => Bool.True
		_ => Bool.False
	}
	if !supported {
		return Stdout.line!("skipped: roc-fuzz runs only on Apple Silicon macOS and x86-64 Linux")
	}
	names = target_names!()?
	if names.is_empty() {
		return fail!("no fuzz targets under fuzz/")
	}
	Path.create_all!(Path.utf8(".roc-fuzz/reports"))?
	var $builds = List.with_capacity(names.len())
	for name in names {
		$builds = $builds.append(start_build!(name))
	}
	var $failed = 0.U64
	var $position = 0.U64
	for name in names {
		built = match $builds.get($position) {
			Ok(build) => finish_build!(name, build)?
			Err(_) => Bool.False
		}
		$position = $position + 1
		executable = ".roc-fuzz/${name}"
		corpus = ".roc-fuzz/corpus/${name}"
		# Every run explores from an empty corpus, as CI does.
		for stale in [corpus, ".roc-fuzz/reports/${name}", ".roc-fuzz/reports/${name}-check"] {
			match Path.delete_all!(Path.utf8(stale)) {
				_ => {}
			}
		}
		Path.create_all!(Path.utf8(corpus))?
		steps = [
			["roc", "test", "fuzz/${name}/main.roc"],
			[executable, "check", "--report-dir=.roc-fuzz/reports/${name}-check"],
			[executable, "run", corpus, "--time=1", "--runs=64", "--max-input-size=4096", "--timeout=10", "--report-dir=.roc-fuzz/reports/${name}"],
		]
		var $ok = built
		for argv in steps {
			if $ok {
				$ok = step!(argv)?
			}
		}
		Stdout.line!(" [${$position.to_str()}/${names.len().to_str()}] ${name} ${if ($ok) "PASS" else "FAIL"}")?
		if !$ok {
			$failed = $failed + 1
		}
	}
	Stdout.line!("Summary: ${(names.len() - $failed).to_str()} passed, ${$failed.to_str()} failed")?
	if ($failed > 0) Err(Exit(1)) else Ok({})
}

build_args : Str -> List(Str)
build_args = |name| ["build", "--fuzz", "fuzz/${name}/main.roc", "--output=.roc-fuzz/${name}"]

# Start building a target with both output streams captured together.
start_build! = |name|
	Cmd.new("roc").args(build_args(name).map(OsStr.from_str)).stdout(Capture).stderr(MergeWithStdout).spawn!()

# Wait for a target's build, print its command and output, and report whether it succeeded.
finish_build! = |name, build| {
	Stdout.line!("+ roc ${Str.join_with(build_args(name), " ")}")?
	match build {
		Ok(child) =>
			match child.wait!() {
				Ok(output) => {
					Stdout.write_bytes!(output.stdout_bytes)?
					Ok(output.status == Exited(0))
				}
				Err(Interrupted) => Err(Interrupted)
				Err(err) => {
					Stderr.line!("error: cannot build ${name}: ${Str.inspect(err)}")?
					Ok(Bool.False)
				}
			}
		Err(Interrupted) => Err(Interrupted)
		Err(err) => {
			Stderr.line!("error: cannot run roc: ${Str.inspect(err)}")?
			Ok(Bool.False)
		}
	}
}

# Every directory under fuzz/ that holds a main.roc, by name, in order.
target_names! : () => Try(List(Str), _)
target_names! = || {
	var $names = List.with_capacity(4)
	for entry in Path.list!(Path.utf8("fuzz"))? {
		if Path.is_file!(Path.join(entry, "main.roc")) == Ok(Bool.True) {
			$names = match Path.display(entry).split_on("/").last() {
				Ok(name) => $names.append(name)
				Err(_) => $names
			}
		}
	}
	Ok($names)
}

# Print a command, run it with inherited output, and report whether it succeeded.
step! : List(Str) => Try(Bool, _)
step! = |argv| {
	Stdout.line!("+ ${Str.join_with(argv, " ")}")?
	match argv {
		[program, .. as rest] =>
			match Cmd.call!(OsStr.from_str(program), rest.map(OsStr.from_str)) {
				Ok({}) => Ok(Bool.True)
				Err(BadExitStatus(_)) => Ok(Bool.False)
				Err(CmdErr(err)) => {
					Stderr.line!("error: cannot run ${program}: ${Str.inspect(err)}")?
					Ok(Bool.False)
				}
				Err(Interrupted) => Err(Interrupted)
			}
		[] => Ok(Bool.False)
	}
}

fail! = |message| {
	Stderr.line!("error: ${message}")?
	Err(Exit(1))
}
