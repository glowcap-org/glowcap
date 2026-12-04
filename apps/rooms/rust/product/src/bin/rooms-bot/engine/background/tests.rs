//! Which calls a command's terminal takes, and the line a command is shown
//! on.
use super::*;
use crate::bot::rooms::Spot;
use rooms_application::live::hosting::{Call, CallId, ObjectId, ShareId};

fn called(object: u64, control: u32, verb: &str, body: &[u8]) -> Called {
	let object = ObjectId(object);
	Called {
		handle: Handle { connection: 0, object },
		call: Call {
			id: CallId(0),
			share: ShareId(0),
			object,
			control: Held(control),
			verb: Word::new(verb).unwrap(),
			body: body.to_vec(),
		},
	}
}

/// Whether the command was told to stop since this was last asked.
fn told(stop: &Notify) -> bool {
	use futures_util::FutureExt;
	stop.notified().now_or_never().is_some()
}

#[test]
fn only_a_terminals_own_stop_call_stops_its_command() {
	let started = Started::default();
	let (stop, _typed) = started.starting(3, TurnId(1));
	const REFUSAL: &str = "no such call";
	// A command that is not hosted yet has no terminal to call.
	assert_eq!(started.take(&called(7, 1, terminal::STOP, b""), REFUSAL), None);
	started.shown(3, called(7, 1, terminal::STOP, b"").handle);
	// A call of an object that is no running command's terminal is not
	// this table's to answer.
	assert_eq!(started.take(&called(8, 1, terminal::STOP, b""), REFUSAL), None);
	for other in [
		called(7, 2, terminal::STOP, b""),
		called(7, 1, "shout", b""),
		called(7, 1, terminal::STOP, b"x"),
	] {
		assert_eq!(started.take(&other, REFUSAL), Some(Err(REFUSAL)));
	}
	assert!(!told(&stop));
	assert_eq!(started.take(&called(7, 1, terminal::STOP, b""), REFUSAL), Some(Ok(())));
	assert!(told(&stop));
	// The command's agent stops it by the row's number.
	started.stop(4);
	assert!(!told(&stop));
	started.stop(3);
	assert!(told(&stop));
	started.ended(3);
	assert_eq!(started.take(&called(7, 1, terminal::STOP, b""), REFUSAL), None);
}

/// A line the session refuses before dispatching it is refused, so its
/// command never starts where no reader sees it, and a line the session
/// takes is posted.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_line_the_session_refuses_before_dispatch_refuses_its_command() {
	use crate::bot::rooms::{Echo, files::Files};
	use rooms_application::{content::session::custody::MAX_EFFECTS, room::links::LineLink};
	let scratch = rooms_testing::scratch::Scratch::create("bot-background-post");
	let store = Store::open(&scratch.join("bot")).unwrap();
	let session = scratch.join("session");
	std::fs::create_dir_all(&session).unwrap();
	let rooms = Files::open(&session);
	let conversation = ConversationId::new("c");
	let links = || LineLinks::new([LineLink::new("terminal", "ocapn://abc.tcp-testing-only/s/one").unwrap()]).unwrap();
	let held: String = (0..MAX_EFFECTS).map(|n| format!("open{n}\n")).collect();
	std::fs::write(session.join("held-opens"), &held).unwrap();
	assert!(post(&rooms, &store, &conversation, "full", links()).await.is_err());
	std::fs::write(session.join("held-opens"), "").unwrap();
	post(&rooms, &store, &conversation, "room", links()).await.unwrap();
	let line = Outgoing {
		conversation: &conversation,
		operation: "room",
		text: "",
		does: &Does::Say {
			links: links(),
			place: Spot::default(),
		},
	};
	assert_eq!(
		rooms.echoed(&line, &crate::bot::rooms::Cursor::start()).await.unwrap(),
		Echo::Found
	);
}

#[test]
fn typing_goes_to_the_named_terminal_by_its_control_and_a_closed_queue_refuses_it() {
	const REFUSAL: &str = "no such call";
	let started = Started::default();
	let (_stop, queue) = started.starting(3, TurnId(1));
	let input = |body: &[u8]| called(7, 1, terminal::INPUT, body);
	started.shown(3, input(b"").handle);
	assert_eq!(
		started.take(&input(b""), REFUSAL),
		Some(Err(REFUSAL)),
		"typing nothing is no call"
	);
	assert_eq!(
		started.take(&called(7, 2, terminal::INPUT, b"x"), REFUSAL),
		Some(Err(REFUSAL))
	);
	assert_eq!(started.take(&input(b"x"), REFUSAL), Some(Ok(())));
	drop(queue);
	assert_eq!(started.take(&input(b"y"), REFUSAL), Some(Err(input::UNREAD)));
}
