app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	xlsx: "../package/main.roc",
}

import pf.Path
import pf.Stdout
import xlsx.Xlsx

main! = |_args| {
	bytes = Xlsx.create(
		[
			{
				name: "Scores",
				rows: [
					[Text("Name"), Text("Email"), Text("Score")],
					[Text("Alice"), Text("alice@example.com"), Number(95)],
					[Text("Bob"), Text("bob@example.com"), Number(87)],
					[Text("Carol"), Text("carol@example.com"), Number(92)],
				],
			},
		],
	)?

	Path.write_bytes!(Path.utf8("example.xlsx"), bytes)?
	Stdout.line!("Wrote example.xlsx (${bytes.len().to_str()} bytes)")
}
