use super::*;
use crate::bot::adapter::external::wire::Reply;
use serde_json::Value;

#[test]
fn a_result_belongs_to_its_connection_even_when_request_numbers_repeat() {
	let routes = Shared::default();
	let (result, received) = mpsc::channel();
	let (writer, _reader) = UnixStream::pair().unwrap();
	let mut first = Session::new(writer);
	first.waiting.insert(1, result);
	locked(&routes).insert("first".into(), first);
	let deliver = |key: &str, outcome: Outcome| {
		session_lines(
			&mut reply(1, outcome, false).as_bytes(),
			&routes,
			key,
			&Environment::new(),
		)
		.unwrap();
	};
	deliver("second", Outcome::Over);
	deliver("first", Outcome::Taken);
	assert_eq!(received.try_recv(), Ok(Outcome::Taken));
}

/// The line a plug replies to the command numbered `request` with.
fn reply(request: u64, outcome: Outcome, ended: bool) -> String {
	let reply = Line::Reply(Reply {
		request,
		outcome,
		ended,
	});
	format!("{}\n", json!(reply))
}

#[test]
fn a_command_reaches_the_session_its_turn_names_and_reads_the_plugs_result() {
	let shared = Shared::default();
	let served = |shared: &Shared| {
		let (ours, theirs) = UnixStream::pair().unwrap();
		let shared = shared.clone();
		(ours, std::thread::spawn(move || serve(&theirs, &shared).unwrap()))
	};
	let (session, session_served) = served(&shared);
	let mut lines = BufReader::new(session.try_clone().unwrap());
	write_line(&session, &Line::Hello(Environment::new())).unwrap();
	let Connected { key } = frame(&mut lines, MAX_REQUEST_BYTES).unwrap().unwrap();
	let answered = |line: Value| {
		let (command, command_served) = served(&shared);
		write_line(&command, &line).unwrap();
		let answer: Option<Outcome> = frame(&mut BufReader::new(&command), MAX_REQUEST_BYTES)
			.unwrap()
			.unwrap();
		command_served.join().unwrap();
		answer
	};
	// A line that is no command reaches no session.
	let no_command = Some(Outcome::Invalid(NO_COMMAND.into()));
	assert_eq!(
		answered(json!({"command": {"verb": "answer", "text": "x"}})),
		no_command
	);
	assert_eq!(answered(json!({"show": {"kind": "stop", "id": "k.1"}})), no_command);
	let plug = std::thread::spawn(move || {
		let Numbered { request, command } = frame::<Numbered<Command>>(&mut lines, MAX_REQUEST_BYTES)
			.unwrap()
			.unwrap();
		assert!(matches!(command, Command::Answer { text, .. } if text == "done"));
		lines
			.get_ref()
			.write_all(reply(request, Outcome::Taken, true).as_bytes())
			.unwrap();
	});
	let answer = json!({"command": {"verb": "answer", "id": format!("{key}.1"), "text": "done"}});
	assert_eq!(answered(answer), Some(Outcome::Taken));
	plug.join().unwrap();
	session.shutdown(std::net::Shutdown::Both).unwrap();
	session_served.join().unwrap();
	assert!(locked(&shared).is_empty());
}

#[test]
fn a_command_for_no_turn_or_an_unknown_session_has_no_effect() {
	let shared = Shared::default();
	let thought = |id: &str| Command::Thought {
		id: id.into(),
		text: "x".into(),
	};
	assert_eq!(
		requested(&shared, &thought("gone.one")),
		Some(Outcome::Invalid(NO_ID.into()))
	);
	assert_eq!(requested(&shared, &thought("gone.1")), Some(Outcome::Over));
	assert!(locked(&shared).is_empty());
}

fn fail(text: &str) -> Command {
	Command::Fail {
		text: text.into(),
		unbegun: false,
		kind: None,
	}
}

/// A session with an open turn that answers the request it reads with
/// `outcome`, or leaves without answering when there is none.
fn session(shared: &Shared, key: &str, outcome: Option<Outcome>) -> std::thread::JoinHandle<Value> {
	let (ours, theirs) = UnixStream::pair().unwrap();
	let mut session = Session::new(ours);
	session.open = Some(format!("{key}.1"));
	locked(shared).insert(key.into(), session);
	let (shared, key) = (shared.clone(), key.to_owned());
	std::thread::spawn(move || {
		let request: Value = frame(&mut BufReader::new(&theirs), MAX_REQUEST_BYTES).unwrap().unwrap();
		let Some(outcome) = outcome else {
			locked(&shared).remove(&key);
			return request;
		};
		let number = request["request"].as_u64().unwrap();
		session_lines(
			&mut reply(number, outcome, false).as_bytes(),
			&shared,
			&key,
			&Environment::new(),
		)
		.unwrap();
		request
	})
}

#[test]
fn a_session_keeps_open_only_a_turn_the_plug_has_not_ended() {
	let shared = Shared::default();
	let (writer, _reader) = UnixStream::pair().unwrap();
	locked(&shared).insert("k".into(), Session::new(writer));
	let left = |lines: &[&str]| {
		session_lines(&mut lines.concat().as_bytes(), &shared, "k", &Environment::new()).unwrap();
		locked(&shared).get_mut("k").unwrap().open.take()
	};
	let shown = |shown: Shown| format!("{}\n", json!(Line::Show(shown)));
	let prompt = &shown(Shown::Prompt {
		id: "k.1".into(),
		text: "go".into(),
		joins: false,
		instructions: None,
		env: Environment::new(),
	});
	let stopped = &shown(Shown::Stop { id: "k.1".into() });
	let (answered, stepped) = (&reply(1, Outcome::Taken, true), &reply(1, Outcome::Taken, false));
	assert_eq!(left(&[]), None);
	assert_eq!(left(&[prompt]), Some("k.1".to_owned()));
	assert_eq!(left(&[prompt, stepped]), Some("k.1".to_owned()));
	assert_eq!(left(&[prompt, answered]), None);
	assert_eq!(left(&[prompt, stopped]), None);
}

#[test]
fn a_command_that_names_no_turn_reaches_every_session_with_an_open_turn() {
	let shared = Shared::default();
	assert_eq!(requested(&shared, &fail("")), Some(Outcome::Over));
	// A session with no open turn is never written to, so one that
	// would give no result costs the command nothing.
	let (idle, _unread) = UnixStream::pair().unwrap();
	locked(&shared).insert("idle".into(), Session::new(idle));
	assert_eq!(requested(&shared, &fail("")), Some(Outcome::Over));
	let unbegun = session(&shared, "unbegun", Some(Outcome::Over));
	let working = session(&shared, "working", Some(Outcome::Taken));
	assert_eq!(requested(&shared, &fail("why")), Some(Outcome::Taken));
	assert_eq!(unbegun.join().unwrap()["command"]["text"], "why");
	assert_eq!(working.join().unwrap()["command"]["verb"], "fail");
	assert_eq!(locked(&shared)["idle"].requests, 0);
}

#[test]
fn a_session_that_gives_no_result_makes_the_answer_unknown_even_if_another_took_it() {
	let shared = Shared::default();
	let working = session(&shared, "working", Some(Outcome::Taken));
	let left = session(&shared, "left", None);
	assert_eq!(requested(&shared, &fail("")), None);
	working.join().unwrap();
	left.join().unwrap();
}
