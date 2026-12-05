use super::{process::Terminal, *};
use rooms_application::live::terminal::Size;
use rooms_testing::scratch::Scratch;
use std::{cell::Cell, os::unix::ffi::OsStrExt, time::Duration};

fn scope(conversation: &str) -> Scope {
	serde_json::from_value(json!({
		"kind": "direct",
		"grant": "a".repeat(64),
		"target": "c".repeat(64),
		"conversation": conversation,
	}))
	.unwrap()
}

fn asked(root: &Path, conversation: &str, id: &str, command: &str) -> Result<Value, Error> {
	let asking = Asking {
		turn: TurnId(1),
		id,
		command,
		directory: root,
	};
	ask(root, scope(conversation), asking, 100, || Ok(()))
}

/// The number of the conversation's latest command named `id`.
fn number(root: &Path, id: &str) -> u64 {
	let rows = rows(root).unwrap();
	rows.iter().rev().find(|row| row.id == id).unwrap().number
}

#[test]
fn asking_again_answers_the_same_command_and_takes_one_place() {
	let root = Scratch::create("bot-background-replay");
	let spent = Cell::new(0);
	let ask_once = || {
		let asking = Asking {
			turn: TurnId(1),
			id: "build",
			command: "make",
			directory: &root,
		};
		ask(&root, scope("one"), asking, 100, || {
			spent.set(spent.get() + 1);
			Ok(())
		})
	};
	let first = ask_once().unwrap();
	assert_eq!(first, json!({"id": "build", "command": "make", "state": "starting"}));
	assert_eq!(ask_once().unwrap(), first);
	assert_eq!(spent.get(), 1);
	assert_eq!(rows(&root).unwrap().len(), 1);
	let other = asked(&root, "one", "build", "make test").unwrap_err();
	assert!(other.to_string().contains("already runs"), "{other}");
}

#[test]
fn a_stopped_turn_asks_every_command_it_started_to_stop_and_no_other() {
	let root = Scratch::create("bot-background-stop-turn");
	asked(&root, "one", "waiting", "make").unwrap();
	asked(&root, "one", "running", "make").unwrap();
	begin(&root, number(&root, "running")).unwrap();
	let other = Asking {
		turn: TurnId(2),
		id: "other",
		command: "make",
		directory: &root,
	};
	ask(&root, scope("one"), other, 100, || Ok(())).unwrap();
	begin(&root, number(&root, "other")).unwrap();
	stop_turn(&root, TurnId(1), 200).unwrap();
	stop_turn(&root, TurnId(1), 300).unwrap();
	let states = rows(&root).unwrap().into_iter().map(|row| (row.id, row.state));
	assert_eq!(
		states.collect::<Vec<_>>(),
		[
			(
				"waiting".into(),
				State::Ended {
					how: End::Stopped,
					at: 200
				}
			),
			("running".into(), State::Running { stop: true }),
			("other".into(), State::Running { stop: false }),
		]
	);
}

#[test]
fn a_bot_runs_a_bounded_count_of_commands_at_once() {
	let root = Scratch::create("bot-background-bound");
	for at in 0..MAX_RUNNING {
		asked(&root, "one", &format!("c{at}"), "sleep 1").unwrap();
	}
	let refused = asked(&root, "two", "more", "sleep 1").unwrap_err();
	assert!(refused.to_string().contains("Stop one first"), "{refused}");
	end(&root, number(&root, "c0"), End::Exited(0), 100).unwrap();
	asked(&root, "two", "more", "sleep 1").unwrap();
}

#[test]
fn a_command_stopped_before_it_starts_never_begins() {
	let root = Scratch::create("bot-background-early-stop");
	asked(&root, "one", "build", "make").unwrap();
	let stopped = stop(&root, &scope("one"), "build", 101).unwrap();
	assert_eq!(stopped["state"], "stopped");
	assert!(!begin(&root, number(&root, "build")).unwrap());
	// Stopping it again changes nothing and is not an error.
	assert_eq!(stop(&root, &scope("one"), "build", 102).unwrap(), stopped);
}

#[test]
fn a_running_command_is_asked_to_stop_and_ends_once() {
	let root = Scratch::create("bot-background-stop");
	asked(&root, "one", "build", "make").unwrap();
	let build = number(&root, "build");
	assert!(begin(&root, build).unwrap());
	assert!(!begin(&root, build).unwrap(), "a command begins once");
	assert_eq!(stop(&root, &scope("one"), "build", 101).unwrap()["state"], "stopping");
	end(&root, build, End::Stopped, 102).unwrap();
	// A later end leaves the first in place.
	end(&root, build, End::Exited(0), 103).unwrap();
	assert_eq!(
		list(&root, &scope("one")).unwrap(),
		json!([{"id": "build", "command": "make", "state": "stopped"}])
	);
}

#[test]
fn another_conversation_neither_lists_nor_stops_a_command() {
	let root = Scratch::create("bot-background-scope");
	asked(&root, "one", "build", "make").unwrap();
	assert_eq!(list(&root, &scope("two")).unwrap(), json!([]));
	assert!(stop(&root, &scope("two"), "build", 101).is_err());
	assert!(show(&root, &scope("two"), "build").is_err());
	// The same id in another conversation is another command.
	asked(&root, "two", "build", "make docs").unwrap();
	assert_eq!(list(&root, &scope("one")).unwrap()[0]["command"], "make");
}

#[test]
fn a_restart_ends_every_unfinished_command_as_lost() {
	let root = Scratch::create("bot-background-recover");
	recover(&root, 100).unwrap();
	assert!(mark(&root).unwrap().is_none(), "recovering nothing writes nothing");
	asked(&root, "one", "waiting", "make").unwrap();
	asked(&root, "one", "running", "make").unwrap();
	asked(&root, "one", "done", "make").unwrap();
	begin(&root, number(&root, "running")).unwrap();
	end(&root, number(&root, "done"), End::Exited(2), 100).unwrap();
	recover(&root, 200).unwrap();
	let states: Vec<_> = list(&root, &scope("one"))
		.unwrap()
		.as_array()
		.unwrap()
		.iter()
		.map(|row| (row["id"].clone(), row["state"].clone(), row["code"].clone()))
		.collect();
	assert_eq!(
		states,
		[
			(json!("waiting"), json!("lost"), Value::Null),
			(json!("running"), json!("lost"), Value::Null),
			(json!("done"), json!("exited"), json!(2)),
		]
	);
}

#[test]
fn an_ended_command_gives_up_its_id_and_a_full_table_its_oldest_row() {
	let root = Scratch::create("bot-background-full");
	for at in 0..MAX_ROWS {
		let id = format!("c{at}");
		asked(&root, "one", &id, "true").unwrap();
		let number = number(&root, &id);
		let mut tail = tail();
		tail.push(&Change::Write(b"done\n".to_vec())).unwrap();
		tail.save(&root, number).unwrap();
		end(&root, number, End::Exited(0), 100).unwrap();
	}
	assert!(tail_path(&root, 0).exists());
	asked(&root, "one", "next", "true").unwrap();
	let held = rows(&root).unwrap();
	assert_eq!(held.len(), MAX_ROWS);
	assert_eq!(held[0].id, "c1");
	assert!(!tail_path(&root, 0).exists(), "a dropped row left its output");
	// A new command under an ended one's id replaces that row and its output.
	asked(&root, "one", "c5", "false").unwrap();
	let held = rows(&root).unwrap();
	assert_eq!(held.iter().filter(|row| row.id == "c5").count(), 1);
	assert!(!tail_path(&root, 5).exists());
	// Rows that ended long enough ago go when the next command is asked for.
	let asking = Asking {
		turn: TurnId(1),
		id: "later",
		command: "true",
		directory: &root,
	};
	end(&root, number(&root, "next"), End::Exited(0), 100).unwrap();
	end(&root, number(&root, "c5"), End::Exited(0), 100).unwrap();
	ask(&root, scope("one"), asking, 100 + KEPT_SECS, || Ok(())).unwrap();
	assert_eq!(rows(&root).unwrap().len(), 1);
}

#[test]
fn a_refused_command_takes_no_row() {
	let root = Scratch::create("bot-background-refused");
	for (id, command) in [("", "make"), ("a b", "make"), ("build", " "), ("build", "a\0b")] {
		assert!(asked(&root, "one", id, command).is_err(), "{id:?} {command:?}");
	}
	let asking = Asking {
		turn: TurnId(1),
		id: "build",
		command: "make",
		directory: Path::new("relative"),
	};
	assert!(ask(&root, scope("one"), asking, 100, || Ok(())).is_err());
	let deep = PathBuf::from(format!("/{}", "d".repeat(MAX_DIRECTORY_BYTES)));
	let unwritable = PathBuf::from(std::ffi::OsStr::from_bytes(b"/tmp/\xff"));
	for directory in [&deep, &unwritable] {
		let spent = Cell::new(false);
		let asking = Asking {
			turn: TurnId(1),
			id: "build",
			command: "make",
			directory,
		};
		assert!(
			ask(&root, scope("one"), asking, 100, || {
				spent.set(true);
				Ok(())
			})
			.is_err()
		);
		assert!(
			!spent.get(),
			"{directory:?} is refused before the turn's place is spent"
		);
	}
	let asking = Asking {
		turn: TurnId(1),
		id: "build",
		command: "make",
		directory: &root,
	};
	let no_place = ask(&root, scope("one"), asking, 100, || {
		Err(Error::Usage("no place".into()))
	});
	assert!(no_place.is_err());
	assert!(mark(&root).unwrap().is_none());
}

#[test]
fn output_reads_as_the_terminal_shows_it() {
	let root = Scratch::create("bot-background-output");
	asked(&root, "one", "build", "make").unwrap();
	let build = number(&root, "build");
	assert_eq!(show(&root, &scope("one"), "build").unwrap()["output"], "");
	let mut tail = tail();
	for write in [
		&b"\x1b[32mok\x1b[0m one\r\n  0%\r 50%\r100%\r\n"[..],
		"x".repeat(100).as_bytes(),
		b"\r\n\r\n",
	] {
		tail.push(&Change::Write(write.to_vec())).unwrap();
	}
	assert!(tail.unsaved());
	tail.save(&root, build).unwrap();
	assert!(!tail.unsaved());
	let shown = show(&root, &scope("one"), "build").unwrap();
	// Colors are applied and not shown, a line drawn over shows its last
	// drawing, and a line wider than the terminal is one line.
	assert_eq!(shown["output"], format!("ok one\n100%\n{}", "x".repeat(100)));
}

/// A tail over a terminal of the default size that nothing has written to.
fn tail() -> Tail {
	Tail::new(terminal::Terminal::new("build".into(), "make".into(), Size::DEFAULT, None).unwrap())
}

/// The tail trims as the reader's terminal does, from the lexer state at the
/// cut, so a cut inside an escape sequence draws no part of it. The agent
/// reads the latest of what is drawn, within its bound.
#[test]
fn a_tail_cut_inside_an_escape_draws_no_escape_text() {
	use terminal::MAX_WRITE_BYTES;
	let root = Scratch::create("bot-background-escape");
	asked(&root, "one", "build", "make").unwrap();
	let build = number(&root, "build");
	let mut tail = tail();
	let mut second = vec![b'a'; MAX_WRITE_BYTES - 1];
	second.push(0x1b);
	let mut third = b"[31m".to_vec();
	third.resize(MAX_WRITE_BYTES, b'b');
	let rest = std::iter::repeat_n(vec![b'b'; MAX_WRITE_BYTES], 13);
	for write in [vec![b'a'; MAX_WRITE_BYTES], second, third].into_iter().chain(rest) {
		tail.push(&Change::Write(write)).unwrap();
	}
	assert_eq!(tail.terminal.bytes().len(), terminal::MAX_BYTES);
	tail.push(&Change::Write(b"z".to_vec())).unwrap();
	assert!(tail.terminal.bytes().starts_with(b"[31m"));
	let screen = tail.terminal.screen();
	let first = screen.history().chain(screen.rows()).next().unwrap().text();
	assert!(!first.contains('['), "{first}");
	tail.save(&root, build).unwrap();
	let text = output(&root, build).unwrap();
	assert!(text.len() <= MAX_SHOWN_BYTES && text.ends_with('z'), "{}", text.len());
	assert!(!text.contains('['));
}

/// Drawn text past the bound loses its oldest part, at a whole line when one
/// ends near the cut and at a character otherwise.
#[test]
fn shown_text_past_its_bound_keeps_its_latest_whole_lines_and_characters() {
	let mut lines = tail();
	for at in 0..3000 {
		lines
			.push(&Change::Write(format!("line {at:04}\r\n").into_bytes()))
			.unwrap();
	}
	let text = shown(&lines.terminal.screen());
	assert!(text.len() <= MAX_SHOWN_BYTES && text.starts_with("line ") && text.ends_with("line 2999"));
	let mut wide = tail();
	let write = "\u{4e2d}".repeat(terminal::MAX_WRITE_BYTES / 3);
	for _ in 0..4 {
		wide.push(&Change::Write(write.clone().into_bytes())).unwrap();
	}
	let text = shown(&wide.terminal.screen());
	assert!(
		text.len() <= MAX_SHOWN_BYTES && text.starts_with('\u{4e2d}'),
		"{}",
		text.len()
	);
}

/// Everything the command prints until every process that held its end of
/// the terminal has gone.
async fn printed(output: &process::Output) -> String {
	let mut all = Vec::new();
	let mut buffer = [0; 4096];
	loop {
		let read = tokio::time::timeout(Duration::from_secs(10), output.read(&mut buffer)).await;
		match read.expect("the command's output never ended").unwrap() {
			0 => break,
			count => all.extend_from_slice(&buffer[..count]),
		}
	}
	String::from_utf8(all).unwrap()
}

#[tokio::test]
async fn a_command_prints_to_a_terminal_and_ends_with_its_status() {
	let root = Scratch::create("bot-background-process");
	let command = "test -t 0 && test -t 1 && test -t 2 && echo \"$TERM in $(pwd)\"; exit 3";
	let (mut process, output, _input) = Terminal::open(Size::DEFAULT)
		.unwrap()
		.start(command, &root, &root, "background-0")
		.unwrap();
	let here = std::fs::canonicalize(&*root).unwrap();
	assert_eq!(
		printed(&output).await,
		format!("xterm-256color in {}\r\n", here.display())
	);
	process.exited().await.unwrap();
	assert_eq!(process.finish(false).await, End::Exited(3));
	assert!(!root.join("background-0").exists());
}

#[tokio::test]
async fn what_is_typed_reaches_the_command_as_a_line_the_terminal_echoes() {
	let root = Scratch::create("bot-background-process-typed");
	let (mut process, output, input) = Terminal::open(Size::DEFAULT)
		.unwrap()
		.start("read line; echo \"got $line\"", &root, &root, "background-0")
		.unwrap();
	let mut typed: &[u8] = b"hi\r";
	while !typed.is_empty() {
		typed = &typed[input.write(typed).await.unwrap()..];
	}
	assert_eq!(printed(&output).await, "hi\r\ngot hi\r\n");
	process.exited().await.unwrap();
	assert_eq!(process.finish(false).await, End::Exited(0));
}

#[tokio::test]
async fn stopping_a_command_ends_every_process_it_started() {
	let root = Scratch::create("bot-background-process-stop");
	let (process, output, _input) = Terminal::open(Size::DEFAULT)
		.unwrap()
		.start("sleep 30 & echo started; sleep 30", &root, &root, "background-0")
		.unwrap();
	let mut buffer = [0; 64];
	let count = output.read(&mut buffer).await.unwrap();
	assert_eq!(&buffer[..count], b"started\r\n");
	assert_eq!(process.finish(true).await, End::Stopped);
	// The terminal closes only once the shell and the command it left
	// running have both gone.
	assert_eq!(printed(&output).await, "");
	assert!(!root.join("background-0").exists());
}

#[tokio::test]
async fn a_command_killed_by_a_signal_ends_with_the_shell_form_of_its_status() {
	let root = Scratch::create("bot-background-process-signal");
	let (mut process, _output, _input) = Terminal::open(Size::DEFAULT)
		.unwrap()
		.start("kill -TERM $$", &root, &root, "background-0")
		.unwrap();
	process.exited().await.unwrap();
	assert_eq!(process.finish(false).await, End::Exited(128 + 15));
}

#[test]
fn the_widest_table_still_fits_its_file() {
	// Every byte a control character, which JSON writes widest, except in the
	// command, which holds none but a newline or a tab, so a quote is widest.
	let wide = |bytes: usize| "\u{1}".repeat(bytes);
	let row = |number| Row {
		number,
		scope: scope(&wide(MAX_CONVERSATION_BYTES)),
		turn: TurnId(u64::MAX),
		id: "i".repeat(48),
		command: "\"".repeat(MAX_COMMAND_BYTES),
		directory: PathBuf::from(format!("/{}", wide(MAX_DIRECTORY_BYTES - 1))),
		asked: u64::MAX,
		state: State::Ended {
			how: End::Failed(Reason::cut(wide(MAX_REASON_BYTES))),
			at: u64::MAX,
		},
	};
	let table = Commands {
		next: u64::MAX,
		rows: (0..MAX_ROWS as u64).map(row).collect(),
	};
	assert!(table.rows.iter().all(Row::valid));
	let bytes = serde_json::to_vec(&table).unwrap();
	assert!(
		bytes.len() <= Commands::MAX_BYTES,
		"{} > {}",
		bytes.len(),
		Commands::MAX_BYTES
	);
}

#[test]
fn a_long_reason_is_cut_on_a_character_and_a_longer_one_does_not_read() {
	let cut = Reason::cut("é".repeat(MAX_REASON_BYTES));
	assert!(cut.as_str().len() <= MAX_REASON_BYTES);
	assert!(cut.as_str().ends_with('…'));
	let short = Reason::cut("no such directory".into());
	assert_eq!(short.as_str(), "no such directory");
	let long = json!("x".repeat(MAX_REASON_BYTES + 1));
	assert!(serde_json::from_value::<Reason>(long).is_err());
}
