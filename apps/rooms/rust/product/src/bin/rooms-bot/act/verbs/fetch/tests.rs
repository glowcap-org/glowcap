use super::super::super::curtailing;
use super::*;
use crate::bot::{classify::Seq, rooms::Cursor};

fn line(id: &str, indexes: &[usize]) -> ContextLine {
	ContextLine {
		ambient: true,
		seq: Seq(1),
		event: Cursor::new(format!("event-{id}")).unwrap(),
		line: id.into(),
		from: Some("ann".into()),
		text: "see this".into(),
		files: indexes
			.iter()
			.map(|index| Attachment {
				token: format!("token-{id}"),
				index: *index,
				name: format!("{id}-{index}.txt"),
				mime: "text/plain".into(),
				size: 1,
				width: 0,
				height: 0,
			})
			.collect(),
	}
}

/// The name of the file `flags` choose among the lines a ring holds, or the
/// refusal.
fn choose(flags: &[(&str, &str)]) -> Result<String, String> {
	let mut request = Request::tool("fetch");
	for (flag, value) in flags {
		request.named.insert((*flag).into(), vec![(*value).into()]);
	}
	let earlier = [line("", &[0]), line("7", &[3]), line("8", &[0, 1]), line("9", &[])];
	chosen(&request, &earlier)
		.map(|file| file.name.clone())
		.map_err(|error| error.to_string())
}

#[test]
fn a_line_and_an_index_choose_one_file() {
	assert_eq!(choose(&[("line", "7")]).unwrap(), "7-3.txt");
	assert_eq!(choose(&[("line", "7"), ("index", "3")]).unwrap(), "7-3.txt");
	assert_eq!(choose(&[("line", "8"), ("index", "1")]).unwrap(), "8-1.txt");
}

/// A request and a line that did not address the bot are in rings of their
/// own, so both can hold one id. The newer line's file is the one saved,
/// whichever ring it is in and whichever was stored first.
#[test]
fn a_line_id_in_both_rings_chooses_the_newer_lines_file() {
	use crate::bot::{classify::Trigger, rooms::ConversationId};
	let scratch = rooms_testing::scratch::Scratch::create("bot-fetch-reused");
	let store = store::Store::open(&scratch).unwrap();
	let mut request = Request::tool("fetch");
	request.named.insert("line".into(), vec!["7".into()]);
	for (id, asked, passed, asked_first) in [
		("c1", 1, 2, true),
		("c2", 1, 2, false),
		("c3", 2, 1, true),
		("c4", 2, 1, false),
	] {
		let conversation = ConversationId::new(id);
		let kept = |seq: u64| ContextLine {
			seq: Seq(seq),
			event: Cursor::new(format!("event-{seq}")).unwrap(),
			..line("7", &[seq as usize])
		};
		let ask = || {
			let line = kept(asked);
			let trigger = Trigger {
				opening_until: None,
				scope: None,
				seq: line.seq,
				event: line.event,
				line: line.line,
				said: None,
				from: line.from,
				text: line.text,
				files: line.files,
				thread: Default::default(),
			};
			context::remember(&store, &conversation, &[trigger]);
		};
		if asked_first {
			ask();
		}
		context::append(&store, id, vec![kept(passed)]).unwrap();
		if !asked_first {
			ask();
		}
		let recent = context::fetchable(store.root(), id).unwrap();
		assert_eq!(recent.len(), 2, "{id}");
		assert_eq!(chosen(&request, &recent).unwrap().name, "7-2.txt", "{id}");
	}
}

#[test]
fn a_request_that_names_no_line_is_refused() {
	for flags in [&[][..], &[("line", "")], &[("index", "0")]] {
		assert_eq!(choose(flags).unwrap_err(), "--line is required", "{flags:?}");
	}
}

#[test]
fn a_line_that_is_not_kept_or_has_no_files_is_refused_with_what_to_use() {
	for id in ["6", " 7", "07", "9"] {
		let refused = choose(&[("line", id)]).unwrap_err();
		assert!(refused.contains(&format!("{id:?}")), "{refused}");
		assert!(refused.contains("Use a `line` and `index`"), "{refused}");
	}
}

#[test]
fn several_files_need_an_index_and_the_refusal_names_each() {
	let refused = choose(&[("line", "8")]).unwrap_err();
	assert!(
		refused.contains("--index is required") && refused.ends_with("index 0, 1"),
		"{refused}"
	);
}

#[test]
fn an_index_no_file_has_is_refused_with_the_ones_there_are() {
	for index in ["0", "4", "03", "+3", "x", ""] {
		let refused = choose(&[("line", "7"), ("index", index)]).unwrap_err();
		assert!(refused.contains(&format!("no file with index {index:?}")), "{refused}");
		assert!(refused.contains("have index 3."), "{refused}");
	}
}

/// The agent is told when the session restarted after a file was posted, and
/// when a file is no longer held, and to ask for the file again in both. A
/// fetch that used up the command's time says that. Every other failure keeps
/// the session's own words, and so does a fetch the client stopped.
#[test]
fn a_failed_fetch_is_told_in_words_the_agent_can_act_on() {
	use rooms_services::session::attached::ClientError;
	let (curtail, curtailed) = curtailing();
	let budget = Budget::starting(None).curtailed_by(curtailed);
	let unfetched = |cause| super::unfetched(&cause, &budget);
	let peer = |line: String| unfetched(ViewError::Peer(ClientError::RefusedObservation(line))).to_string();
	let restarted = peer(FailureCode::ActivityCursorStale.line("the token"));
	assert!(
		restarted.contains("session restarted") && restarted.contains("Ask for it to be posted again"),
		"{restarted}"
	);
	// A room answers this too, so it says nothing of the session.
	let gone = peer(FailureCode::BlobExpired.line("the file"));
	assert!(
		gone.contains("no longer held. Ask for it to be posted again") && !gone.contains("session"),
		"{gone}"
	);
	let other = peer(FailureCode::PeerOffline.line("nobody holds it"));
	assert!(other.contains("nobody holds it"), "{other}");
	let Error::Action { response, message } = unfetched(ViewError::Cancelled) else {
		panic!("a cut fetch is told as a failed action");
	};
	assert!(message.contains("this command's time ran out"), "{message}");
	assert_eq!(response["error"]["class"], "session-request-timed-out");
	assert_eq!(response["error"]["retry"], "soon");
	curtail.now();
	let stopped = unfetched(ViewError::Cancelled).to_string();
	assert!(stopped.contains(&ViewError::Cancelled.to_string()), "{stopped}");
	let access = unfetched(ViewError::CannotOpenFiles).to_string();
	assert!(access.contains("--allow=readFile"), "{access}");
}

/// A command that waited for its turn's inbox while the turn ended makes no
/// directory there, and neither does one whose own time passed first or whose
/// client stopped it, each told as that. A turn still running gets its inbox.
#[tokio::test]
async fn a_command_that_holds_the_inbox_after_its_turn_ended_makes_nothing() {
	use crate::bot::{
		classify::Trigger,
		ledger::{Asked, Ledger},
		rooms::{ConversationId, Kind},
	};
	use futures_util::FutureExt;
	let scratch = rooms_testing::scratch::Scratch::create("bot-fetch-ended-turn");
	let store = store::Store::open(&scratch).unwrap();
	let mut ledger = Ledger::start(&store, Cursor::start()).unwrap();
	let conversation = ConversationId::new("room");
	let asked = Asked {
		conversation: conversation.clone(),
		kind: Kind::Room,
		triggers: vec![Trigger {
			opening_until: None,
			scope: None,
			seq: Seq(1),
			event: Cursor::new("1").unwrap(),
			line: "one".into(),
			said: None,
			from: None,
			text: "use the plan".into(),
			files: Vec::new(),
			thread: Default::default(),
		}],
	};
	let id = ledger.begin(&store, asked).unwrap();
	ledger.start_run(&store, id, 0).unwrap();
	let mut turn = Turn {
		bot: store.root().into(),
		conversation: conversation.to_string(),
		id,
		place: Default::default(),
		workdir: None,
		shared_route: None,
		private_scope: None,
		by_tool: false,
		budget: Budget::starting(None),
	};
	let managed = store.workdir("room").unwrap();
	assert!(entered(&turn, store.root(), &managed).await.is_ok());
	assert!(managed.join("inbox").is_dir());
	std::fs::remove_dir_all(managed.join("inbox")).unwrap();

	let writing = inbox::tests::holding(&store, id);
	turn.budget = Budget::starting(Some(std::time::SystemTime::now()));
	let outwaited = entered(&turn, store.root(), &managed).await.err().unwrap().to_string();
	assert!(outwaited.contains(&inbox::outwaited().message), "{outwaited}");
	let (curtail, curtailed) = curtailing();
	turn.budget = Budget::starting(None).curtailed_by(curtailed);
	curtail.now();
	let stopped = entered(&turn, store.root(), &managed).await.err().unwrap().to_string();
	assert!(stopped.contains(&ViewError::Cancelled.to_string()), "{stopped}");
	turn.budget = Budget::starting(None);
	let mut entering = std::pin::pin!(entered(&turn, store.root(), &managed));
	assert!(entering.as_mut().now_or_never().is_none(), "the command did not wait");
	ledger.done(&store, id).unwrap();
	drop(writing);
	assert!(matches!(entering.await, Err(Error::Declined(_))));
	assert!(!managed.join("inbox").exists(), "the ended turn's inbox was made again");
}
