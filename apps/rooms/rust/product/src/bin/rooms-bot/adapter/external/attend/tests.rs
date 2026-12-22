use super::*;

#[test]
fn a_result_belongs_to_its_connection_even_when_request_numbers_repeat() {
	let routes = Shared::default();
	let (reply, received) = mpsc::channel();
	let (writer, _reader) = UnixStream::pair().unwrap();
	let mut first = Session::new(writer);
	first.waiting.insert(1, reply);
	locked(&routes).insert("first".into(), first);
	let deliver = |key: &str, taken: bool| {
		let bytes = format!("{}\n", json!({"result":{"request":1,"taken":taken}}));
		session_lines(&mut bytes.as_bytes(), &routes, key, &Value::Null).unwrap();
	};
	deliver("second", false);
	deliver("first", true);
	assert_eq!(received.try_recv(), Ok(Outcome::Taken));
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
	let mut line = || frame(&mut lines, MAX_REQUEST_BYTES).unwrap().unwrap();
	write_line(&session, &wire::hello(Map::new())).unwrap();
	let key = wire::connected_of(&line()).unwrap().to_owned();
	let (command, command_served) = served(&shared);
	write_line(
		&command,
		&json!({"verb": "answer", "id": format!("{key}.1"), "text": "done"}),
	)
	.unwrap();
	let request = line();
	assert_eq!(request["text"], "done");
	write_line(
		&session,
		&json!({"result": {"request": request["request"], "taken": true}}),
	)
	.unwrap();
	let answer = frame(&mut BufReader::new(&command), MAX_REQUEST_BYTES)
		.unwrap()
		.unwrap();
	assert_eq!(Outcome::of(&answer), Some(Outcome::Taken));
	command_served.join().unwrap();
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
		let request = frame(&mut BufReader::new(&theirs), MAX_REQUEST_BYTES).unwrap().unwrap();
		let Some(outcome) = outcome else {
			locked(&shared).remove(&key);
			return request;
		};
		let bytes = format!("{}\n", Reply::to(&request, &outcome, false));
		session_lines(&mut bytes.as_bytes(), &shared, &key, &Value::Null).unwrap();
		request
	})
}

#[test]
fn a_session_keeps_open_only_a_turn_the_plug_has_not_ended() {
	let shared = Shared::default();
	let (writer, _reader) = UnixStream::pair().unwrap();
	locked(&shared).insert("k".into(), Session::new(writer));
	let left = |lines: &[Value]| {
		let bytes: String = lines.iter().map(|line| format!("{line}\n")).collect();
		session_lines(&mut bytes.as_bytes(), &shared, "k", &json!({})).unwrap();
		locked(&shared).get_mut("k").unwrap().open.take()
	};
	let prompt = wire::show(wire::shown(PROMPT, "k.1", json!({"text": "go"})));
	let answered = Reply::to(&json!({"request": 1}), &Outcome::Taken, true);
	let stepped = Reply::to(&json!({"request": 1}), &Outcome::Taken, false);
	let stopped = wire::show(wire::shown(STOP, "k.1", json!({})));
	assert_eq!(left(&[]), None);
	assert_eq!(left(std::slice::from_ref(&prompt)), Some("k.1".to_owned()));
	assert_eq!(left(&[prompt.clone(), stepped]), Some("k.1".to_owned()));
	assert_eq!(left(&[prompt.clone(), answered]), None);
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
	assert_eq!(unbegun.join().unwrap()["text"], "why");
	assert_eq!(working.join().unwrap()["verb"], "fail");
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
