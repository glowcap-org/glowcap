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

/// The rings outlive a session whose line ids start over, so two kept lines
/// can share an id, in either ring order.
#[test]
fn a_repeated_line_id_chooses_the_newest_line() {
	let mut request = Request::tool("fetch");
	request.named.insert("line".into(), vec!["7".into()]);
	let older = line("7", &[1]);
	let newer = ContextLine {
		seq: Seq(2),
		event: Cursor::new("event-newer").unwrap(),
		..line("7", &[2])
	};
	for kept in [[older.clone(), newer.clone()], [newer, older]] {
		assert_eq!(chosen(&request, &kept).unwrap().name, "7-2.txt");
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

/// A file listed before the session restarted, and one that is no longer held,
/// are each told as that with what to ask for. Any other cause, a fetch that
/// the command's end cut among them, keeps the session's words.
#[test]
fn a_failed_fetch_is_told_in_words_the_agent_can_act_on() {
	use rooms_services::session::attached::ClientError;
	let peer = |line: String| unfetched(&ViewError::Peer(ClientError::RefusedObservation(line))).to_string();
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
	let cut = unfetched(&ViewError::Cancelled).to_string();
	assert!(cut.contains(&ViewError::Cancelled.to_string()), "{cut}");
	let access = unfetched(&ViewError::CannotOpenFiles).to_string();
	assert!(access.contains("--allow=readFile"), "{access}");
}

/// A command that waited for its turn's inbox while the turn ended makes no
/// directory there, and neither does one whose own time passed first. A turn
/// still running gets its inbox.
#[tokio::test]
async fn a_command_that_holds_the_inbox_after_its_turn_ended_makes_nothing() {
	use super::super::super::Budget;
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
	turn.budget = Budget::starting(None);
	let mut entering = std::pin::pin!(entered(&turn, store.root(), &managed));
	assert!(entering.as_mut().now_or_never().is_none(), "the command did not wait");
	ledger.done(&store, id).unwrap();
	drop(writing);
	assert!(matches!(entering.await, Err(Error::Declined(_))));
	assert!(!managed.join("inbox").exists(), "the ended turn's inbox was made again");
}
