//! Admission against a real ledger: more conversations than the ledger has
//! rows, with triggers before and after the one that waits.
use super::*;
use crate::bot::{
	classify::{Seq, Trigger},
	ledger::{MAX_OPEN, MAX_ROWS, Phase, TurnId},
	rooms::{Cursor, Kind, Spot},
};
use rooms_application::room::{author::Author, line_ref::LineRef};
use rooms_testing::scratch::Scratch;

fn queued(seq: u64) -> Queued {
	Queued {
		kind: Kind::Direct,
		trigger: Trigger {
			opening_until: None,
			scope: None,
			seq: Seq(seq),
			event: Cursor::new(format!("e{seq}")).unwrap(),
			line: format!("l{seq}"),
			said: None,
			from: None,
			text: String::new(),
			files: Vec::new(),
			thread: Spot::default(),
		},
		before: Cursor::new(format!("e{}", seq - 1)).unwrap(),
	}
}

/// One settle as `Loop::settle` runs it: hold, start, and move the cursor,
/// then once more when the cursor move freed rows a waiting trigger needs.
/// Returns the turns it started.
fn settle(lanes: &mut Lanes, ledger: &mut Ledger, store: &Store, read: u64) -> Vec<(ConversationId, TurnId)> {
	let mut started = Vec::new();
	for round in 0..2 {
		if round == 1 && (lanes.oldest_waiting().is_none() || !ledger.has_room()) {
			break;
		}
		hold(
			lanes,
			ledger,
			store,
			&mut Gate::new(1000),
			&Steers::default(),
			&mut Vec::new(),
		)
		.unwrap();
		while let Some((conversation, id)) = lanes.next() {
			lanes.started(&conversation);
			started.push((conversation, id));
		}
		let (cursor, seq) = lanes.oldest_waiting().map_or(
			(Cursor::new(format!("e{read}")).unwrap(), Seq(read + 1)),
			|(before, seq)| (before.clone(), seq),
		);
		ledger.advance(store, &cursor, seq).unwrap();
	}
	started
}

/// Conversations past the ledger's rows each ask once, one more asks, and
/// then each of the first asks again. Every trigger gets a turn, in read
/// order within each conversation, and the ledger holds no finished row after
/// a settle, so the one that waited is never kept out for good.
#[test]
fn the_oldest_unheld_trigger_gets_a_turn_once_the_turns_older_than_it_end() {
	let dir = Scratch::create("bot-intake-wedge");
	let store = Store::open(&dir).unwrap();
	let mut ledger = Ledger::start(&store, Cursor::start()).unwrap();
	let mut lanes = Lanes::default();
	let crowd = MAX_ROWS as u64;
	let conversation = |seq: u64| {
		ConversationId::new(match seq {
			seq if seq <= crowd => format!("c{seq}"),
			seq if seq == crowd + 1 => "x".to_owned(),
			seq => format!("c{}", seq - crowd - 1),
		})
	};
	let last = 2 * crowd + 1;
	for seq in 1..=last {
		lanes.queue(&conversation(seq), queued(seq));
	}
	let mut running = std::collections::VecDeque::from(settle(&mut lanes, &mut ledger, &store, last));
	let mut held: BTreeMap<ConversationId, Vec<u64>> = BTreeMap::new();
	let mut ended = 0;
	while let Some((conversation, id)) = running.pop_front() {
		let Some(Phase::Running { asked, .. }) = ledger.phase(id) else {
			panic!("turn {id:?} is not running");
		};
		held.entry(conversation.clone())
			.or_default()
			.extend(asked.triggers.iter().map(|trigger| trigger.seq.0));
		ledger.done(&store, id).unwrap();
		lanes.release(&conversation);
		running.extend(settle(&mut lanes, &mut ledger, &store, last));
		ended += 1;
		assert!(ended <= last, "more turns ended than there are triggers");
		assert_eq!(
			ledger.open().len(),
			rows_on_disk(&store),
			"a finished row outlived a settle"
		);
		assert!(ledger.open().len() <= MAX_OPEN);
	}
	assert_eq!(lanes.waiting(), 0, "a trigger never got a turn");
	let all: BTreeSet<u64> = held.values().flatten().copied().collect();
	assert_eq!(all, (1..=last).collect(), "a trigger was held twice or never");
	for seqs in held.values() {
		assert!(seqs.is_sorted(), "a conversation's turns ran out of order: {seqs:?}");
	}
	assert_eq!(ledger.cursor_seq(), Seq(last + 1));
}

/// How many rows the ledger file holds, open or finished.
fn rows_on_disk(store: &Store) -> usize {
	let file: serde_json::Value =
		serde_json::from_slice(&std::fs::read(store.root().join(crate::bot::ledger::FILE)).unwrap()).unwrap();
	file["turns"].as_array().unwrap().len()
}

/// A trigger from `from` that says `text`.
fn said(seq: u64, from: Option<&str>, text: &str) -> Queued {
	let mut queued = queued(seq);
	queued.kind = Kind::Room;
	queued.trigger.from = from.map(str::to_owned);
	queued.trigger.said = from.map(|name| {
		let author = match name {
			"ann" => "11111111111111111111111111111111",
			"bob" => "22222222222222222222222222222222",
			_ => panic!("no room seat in the fixture for {name}"),
		};
		LineRef::new(seq, name, seq).unwrap().with_author(Author::parse(author))
	});
	queued.trigger.text = text.to_owned();
	queued
}

fn admit(lanes: &mut Lanes, ledger: &mut Ledger, store: &Store, steers: &Steers) {
	hold(lanes, ledger, store, &mut Gate::new(1000), steers, &mut Vec::new()).unwrap();
}

fn triggers(ledger: &Ledger, id: TurnId) -> Vec<u64> {
	match ledger.phase(id) {
		Some(Phase::Running { asked, .. }) => asked.triggers.iter().map(|trigger| trigger.seq.0).collect(),
		_ => panic!("turn {id:?} is not running"),
	}
}

/// A room turn `ann` asked, with its run in flight and open to what she says.
struct Working {
	_dir: Scratch,
	store: Store,
	ledger: Ledger,
	lanes: Lanes,
	steers: Steers,
	room: ConversationId,
	id: TurnId,
}

fn working(label: &str) -> Working {
	let dir = Scratch::create(label);
	let store = Store::open(&dir).unwrap();
	let mut ledger = Ledger::start(&store, Cursor::start()).unwrap();
	let mut lanes = Lanes::default();
	let steers = Steers::default();
	let room = ConversationId::new("r");
	lanes.queue(&room, said(1, Some("ann"), "@bot build it"));
	admit(&mut lanes, &mut ledger, &store, &steers);
	let (_, id) = lanes.next().unwrap();
	lanes.started(&room);
	ledger.start_run(&store, id, 0).unwrap();
	Working {
		_dir: dir,
		store,
		ledger,
		lanes,
		steers,
		room,
		id,
	}
}

#[test]
fn what_its_asker_says_while_a_turn_works_joins_the_turn_and_is_said_to_its_run() {
	let mut at = working("bot-intake-steer");
	let (_open, mut heard) = at.steers.open(&at.room, at.id, None);
	at.lanes.queue(&at.room, said(2, Some("ann"), "@bot in blue"));
	admit(&mut at.lanes, &mut at.ledger, &at.store, &at.steers);
	assert_eq!(triggers(&at.ledger, at.id), [1, 2]);
	let told = heard.try_recv().unwrap();
	assert!(
		told.contains(r#""from":"ann""#) && told.contains("@bot in blue"),
		"{told}"
	);
	assert_eq!(at.lanes.waiting(), 0);
	assert!(at.lanes.next().is_none(), "what was said also took a turn of its own");
	assert_eq!(at.ledger.open(), [at.id]);
	// A restart rebuilds the turn from the ledger, with what was said.
	let reread = Ledger::load(&at.store).unwrap().unwrap();
	assert_eq!(triggers(&reread, at.id), [1, 2]);
}

#[test]
fn a_line_that_cannot_join_the_working_turn_takes_a_turn_of_its_own() {
	let mut at = working("bot-intake-unsteered");
	let (_open, mut heard) = at.steers.open(&at.room, at.id, None);
	at.lanes.queue(&at.room, said(2, Some("bob"), "@bot and me"));
	admit(&mut at.lanes, &mut at.ledger, &at.store, &at.steers);
	assert_eq!(triggers(&at.ledger, at.id), [1], "someone else");
	assert!(heard.try_recv().is_err(), "someone else");
	assert_eq!(at.ledger.open().len(), 2, "someone else");
}

/// Queue line 2, from the asker of the working turn, with one file.
fn queue_filed(lanes: &mut Lanes, room: &ConversationId) {
	let mut filed = said(2, Some("ann"), "@bot this one");
	filed.trigger.files = vec![crate::bot::rooms::Attachment {
		token: "t".into(),
		index: 0,
		name: "a".into(),
		mime: "text/plain".into(),
		size: 1,
		width: 0,
		height: 0,
	}];
	lanes.queue(room, filed);
}

/// Hold what waits at the [`Working`] `$at`, borrowing its fields apart
/// so a run it opened stays open.
macro_rules! held {
	($at:ident) => {
		hold(
			&mut $at.lanes,
			&mut $at.ledger,
			&$at.store,
			&mut Gate::new(1000),
			&$at.steers,
			&mut Vec::new(),
		)
	};
}

/// The one line `hold` answered as waiting for its files.
fn only(wanted: Vec<Wanted>) -> Wanted {
	let [wanted] = <[Wanted; 1]>::try_from(wanted).unwrap_or_else(|wanted| panic!("{} lines wait", wanted.len()));
	wanted
}

/// What line 2's fetch for `wanted` answers once `files` are what became of
/// its file.
fn landed(wanted: &Wanted, files: Vec<Fetched>) -> Fetch {
	Fetch {
		conversation: wanted.conversation.clone(),
		run: wanted.run,
		waiting: wanted.waiting,
		seq: wanted.trigger.seq,
		files,
	}
}

fn saved() -> Vec<Fetched> {
	vec![Fetched::Saved("inbox/1/1-a".into())]
}

/// A line with files waits in a turn of its own while they are saved, and
/// moves into the working turn once they are.
#[test]
fn a_line_with_files_steers_once_its_files_are_saved() {
	let mut at = working("bot-intake-files");
	let (_open, mut heard) = at.steers.open(&at.room, at.id, None);
	queue_filed(&mut at.lanes, &at.room);
	let wanted = only(held!(at).unwrap());
	assert_eq!((wanted.turn, wanted.trigger.seq), (at.id, Seq(2)));
	assert_eq!(triggers(&at.ledger, wanted.waiting), [2]);
	assert!(heard.try_recv().is_err());
	join(
		&mut at.lanes,
		&mut at.ledger,
		&at.store,
		&at.steers,
		landed(&wanted, saved()),
	)
	.unwrap();
	assert!(heard.try_recv().unwrap().contains("inbox/1/1-a"));
	assert!(!at.steers.keeps(&at.room, Seq(2)), "the told line's files stayed kept");
	assert_eq!(triggers(&at.ledger, at.id), [1, 2]);
	assert_eq!(at.ledger.open(), [at.id]);
	assert_eq!(at.lanes.first_unstarted(&at.room), None);
}

/// A move whose write fails tells the run nothing, and the line keeps its
/// waiting turn.
#[test]
fn a_line_whose_move_is_not_written_keeps_its_waiting_turn() {
	let mut at = working("bot-intake-files-unwritten");
	let (_open, mut heard) = at.steers.open(&at.room, at.id, None);
	queue_filed(&mut at.lanes, &at.room);
	let wanted = only(held!(at).unwrap());
	let displaced = crate::bot::store::Displaced::new(at.store.root());
	let failed = join(
		&mut at.lanes,
		&mut at.ledger,
		&at.store,
		&at.steers,
		landed(&wanted, saved()),
	);
	displaced.restore();
	assert!(matches!(failed, Err(Error::Storage(_))), "{failed:?}");
	assert!(heard.try_recv().is_err());
	assert!(
		!at.steers.keeps(&at.room, Seq(2)),
		"an unmoved line's files stayed kept"
	);
	assert_eq!(triggers(&at.ledger, at.id), [1]);
	assert_eq!(triggers(&at.ledger, wanted.waiting), [2]);
	assert_eq!(at.lanes.first_unstarted(&at.room), Some(wanted.waiting));
}

/// Each run numbers its inbox afresh, so files saved for a run that ended
/// name nothing in the next one: the line keeps its own turn, which fetches
/// them again.
#[test]
fn files_saved_for_an_ended_run_move_nothing_into_the_next() {
	let mut at = working("bot-intake-files-next-run");
	let (open, _) = at.steers.open(&at.room, at.id, None);
	queue_filed(&mut at.lanes, &at.room);
	let first = only(held!(at).unwrap());
	drop(open);
	let (_open, mut heard) = at.steers.open(&at.room, at.id, None);
	join(
		&mut at.lanes,
		&mut at.ledger,
		&at.store,
		&at.steers,
		landed(&first, saved()),
	)
	.unwrap();
	assert!(heard.try_recv().is_err());
	assert!(!at.steers.keeps(&at.room, Seq(2)), "an ended run's files were kept");
	assert_eq!(triggers(&at.ledger, at.id), [1]);
	assert_eq!(triggers(&at.ledger, first.waiting), [2]);
	assert_eq!(at.lanes.first_unstarted(&at.room), Some(first.waiting));
	assert!(held!(at).unwrap().is_empty(), "the held line was fetched again");
}

#[test]
fn a_run_that_takes_nothing_more_leaves_the_line_for_the_next_turn() {
	let mut at = working("bot-intake-closed");
	let (open, mut heard) = at.steers.open(&at.room, at.id, None);
	heard.close();
	at.lanes.queue(&at.room, said(2, Some("ann"), "@bot in blue"));
	admit(&mut at.lanes, &mut at.ledger, &at.store, &at.steers);
	assert_eq!(triggers(&at.ledger, at.id), [1]);
	assert_eq!(at.ledger.open().len(), 2);
	// Once a line waits behind the working turn, what its sender says next
	// follows it, even into a run that takes input again.
	drop(open);
	let (_open, mut heard) = at.steers.open(&at.room, at.id, None);
	at.lanes.queue(&at.room, said(3, Some("ann"), "@bot and fast"));
	admit(&mut at.lanes, &mut at.ledger, &at.store, &at.steers);
	assert!(heard.try_recv().is_err());
	assert_eq!(triggers(&at.ledger, at.id), [1]);
	let waiting = at.ledger.open()[1];
	assert_eq!(triggers(&at.ledger, waiting), [2, 3]);
}

/// A steering fetch in flight when its run ends places nothing in the inbox
/// the next run cleared, whose own file at the same index keeps its bytes,
/// and the line keeps its own turn, which fetches it again.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_fetch_in_flight_when_its_run_ends_places_nothing_in_the_next_runs_inbox() {
	use crate::bot::rooms::files::Files;
	use futures_util::FutureExt;
	use std::{rc::Rc, slice::from_ref};
	use tokio::sync::Notify;
	let mut at = working("bot-intake-files-in-flight");
	let root = at.store.root().to_owned();
	let (session, work) = (root.join("session"), root.join("work"));
	std::fs::create_dir_all(session.join("files")).unwrap();
	std::fs::create_dir_all(&work).unwrap();
	std::fs::write(session.join("files/t-0"), "1").unwrap();
	std::fs::write(session.join("files/t-1"), "2").unwrap();
	let ends = Instant::now() + Duration::from_secs(30);
	let (late_gate, own_gate) = (Rc::new(Notify::new()), Rc::new(Notify::new()));
	let late_rooms = Files::gated(&session, late_gate.clone());
	let own_rooms = Files::gated(&session, own_gate.clone());
	let (open, _) = at.steers.open(&at.room, at.id, None);
	queue_filed(&mut at.lanes, &at.room);
	let wanted = only(held!(at).unwrap());
	let gone = at.steers.gone(&at.room, wanted.run);
	let mut late = std::pin::pin!(until_gone(gone, async {
		let triggers = from_ref(&wanted.trigger);
		let fetched = inbox::fetch_more((&late_rooms, &at.store), &work, at.id, triggers, ends).await;
		fetched.into_iter().next().unwrap_or_default()
	}));
	assert!(late.as_mut().now_or_never().is_none(), "the fetch was not held");
	drop(open);
	let (_open, _) = at.steers.open(&at.room, at.id, None);
	let mut own_trigger = wanted.trigger.clone();
	own_trigger.seq = Seq(3);
	own_trigger.files[0].index = 1;
	let mut own = std::pin::pin!(inbox::fetch(
		(&own_rooms, &at.store),
		&work,
		at.id,
		from_ref(&own_trigger),
		ends
	));
	assert!(
		own.as_mut().now_or_never().is_none(),
		"the next run's fetch was not held"
	);
	late_gate.notify_one();
	let late = late.await;
	own_gate.notify_one();
	own.await;
	let inbox = work.join(format!("inbox/{}", at.id.0));
	assert_eq!(
		std::fs::read_to_string(inbox.join("1-a")).unwrap(),
		"2",
		"the ended run's file"
	);
	let held: Vec<_> = std::fs::read_dir(&inbox)
		.unwrap()
		.map(|entry| entry.unwrap().file_name())
		.collect();
	assert_eq!(held, ["1-a"]);
	join(
		&mut at.lanes,
		&mut at.ledger,
		&at.store,
		&at.steers,
		landed(&wanted, late),
	)
	.unwrap();
	assert_eq!(triggers(&at.ledger, wanted.waiting), [2], "the line left its own turn");
	assert_eq!(at.lanes.first_unstarted(&at.room), Some(wanted.waiting));
}

mod fetches;
