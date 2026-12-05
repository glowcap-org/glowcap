//! How prompts reach Pi and settle: one at a time, taken when Pi inserts
//! them, and given back or refused as a cancel or a close stops the work.
use super::*;

/// The answer Pi gives a prompt sent under `token`.
fn disposed(token: u64, disposition: &str) -> String {
	json!({"id": format!("prompt-{token}"), "type": "response", "command": "prompt", "success": true,
		"data": {"disposition": disposition}})
	.to_string()
}

/// Pi's queue as it names it.
fn queue(steering: &[&str]) -> String {
	json!({"type": "queue_update", "steering": steering, "followUp": []}).to_string()
}

/// Pi's answer to `clear_queue`, naming the steers it took back.
fn cleared(steering: &[&str]) -> String {
	json!({"id": "clear", "type": "response", "command": "clear_queue", "success": true,
		"data": {"steering": steering, "followUp": []}})
	.to_string()
}

fn taken(out: &Out) -> Vec<u64> {
	out.events
		.iter()
		.filter_map(|event| match event {
			Event::Taken(token) => Some(*token),
			_ => None,
		})
		.collect()
}

fn refused(out: &Out) -> Vec<u64> {
	out.events
		.iter()
		.filter_map(|event| match event {
			Event::Refused(token, refusal) if refusal.code == rpc::REQUEST_CANCELLED => Some(*token),
			_ => None,
		})
		.collect()
}

fn settled(aborted: bool) -> String {
	json!({"type": "agent_settled", "aborted": aborted}).to_string()
}

const START: &str = r#"{"type":"agent_start"}"#;

/// Pi at work on prompt 1, with `steers` queued under the tokens after it:
/// each a prompt and the text Pi queues it as.
fn steering(steers: &[(&str, &str)]) -> Pi {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	pi.prompt(1, "first");
	pi.read(&disposed(1, "started"));
	pi.read(START);
	pi.read(&inserted("first"));
	let mut texts = Vec::new();
	for (token, (prompt, queued_as)) in (2..).zip(steers) {
		assert_eq!(pi.prompt(token, prompt).lines, [sent(token, prompt)]);
		texts.push(*queued_as);
		pi.read(&queue(&texts));
		assert!(taken(&pi.read(&disposed(token, "queued"))).is_empty());
	}
	pi
}

/// A steer Pi queues is taken when Pi inserts the text it queued it as,
/// which an expanded command or an extension's rewrite makes other than the
/// prompt. A user message an extension sends takes none.
#[test]
fn a_queued_steer_is_taken_when_pi_inserts_it() {
	let mut pi = steering(&[
		("two", "two"),
		("/skill:x", "the skill, expanded"),
		("four", "four, rewritten"),
	]);
	assert!(taken(&pi.read(&inserted("from an extension"))).is_empty());
	assert!(taken(&pi.read(&inserted("four"))).is_empty());
	assert_eq!(taken(&pi.read(&inserted("four, rewritten"))), [4]);
	assert_eq!(taken(&pi.read(&inserted("two"))), [2]);
	assert_eq!(taken(&pi.read(&inserted("the skill, expanded"))), [3]);
}

/// Pi checks whether it is working only after it reads a prompt, so a
/// prompt waits until Pi has answered the one before it. The user message
/// of the prompt that started work is that prompt, and takes no steer.
#[test]
fn a_prompt_waits_for_pis_answer_to_the_one_before() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	assert_eq!(pi.prompt(1, "/skill:x").lines, [sent(1, "/skill:x")]);
	assert!(pi.prompt(2, "/skill:y").lines.is_empty());
	let started = pi.read(&disposed(1, "started"));
	assert_eq!(taken(&started), [1]);
	assert_eq!(started.lines, [sent(2, "/skill:y")]);
	pi.read(&queue(&["y, expanded"]));
	assert!(taken(&pi.read(&disposed(2, "queued"))).is_empty());
	pi.read(START);
	assert!(taken(&pi.read(&inserted("x, expanded"))).is_empty());
	assert_eq!(taken(&pi.read(&inserted("y, expanded"))), [2]);
}

/// A prompt an extension handles while another starts work leaves that
/// work under way.
#[test]
fn a_handled_prompt_while_work_starts_ends_nothing() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	pi.prompt(1, "first");
	pi.prompt(2, "/cmd");
	pi.read(&disposed(1, "started"));
	let handled = pi.read(&disposed(2, "handled"));
	assert!(matches!(&handled.events[..], [Event::Taken(2)]), "{:?}", handled.events);
}

/// A cancel takes Pi's queue back and aborts. Once Pi settles, the steers
/// it gave back go in again in order, and a prompt sent after the cancel
/// follows them. A steer Pi had already drawn into its work is taken even
/// when Pi also names it given back, and does not go in again.
#[test]
fn a_cancel_keeps_the_queued_steers_for_the_next_work() {
	let mut pi = steering(&[("drawn", "drawn"), ("two", "two")]);
	assert_eq!(
		pi.cancel().lines,
		[command("clear", "clear_queue"), command("abort", "abort")]
	);
	assert!(pi.prompt(4, "three").lines.is_empty(), "the work is stopping");
	assert!(pi.read(&cleared(&["drawn", "two"])).lines.is_empty());
	assert_eq!(taken(&pi.read(&inserted("drawn"))), [2]);
	let settled = pi.read(&settled(true));
	assert!(matches!(&settled.events[..], [Event::Idle(Stop::Cancelled)]));
	assert_eq!(settled.lines, [command("stats", "get_session_stats"), sent(3, "two")]);
	let started = pi.read(&disposed(3, "started"));
	assert_eq!(started.lines, [sent(4, "three")]);
	pi.read(&queue(&["three"]));
	pi.read(&disposed(4, "queued"));
	pi.read(START);
	assert!(
		taken(&pi.read(&inserted("two"))).is_empty(),
		"a started prompt's own message"
	);
	assert_eq!(taken(&pi.read(&inserted("three"))), [4]);
}

/// A prompt sent after a cancel waits until Pi has given its queue back,
/// even after Pi settles, so no work it starts draws a steer Pi still
/// holds.
#[test]
fn a_steer_waits_for_pi_to_give_its_queue_back() {
	let mut pi = steering(&[("two", "two")]);
	pi.cancel();
	assert!(pi.prompt(3, "three").lines.is_empty());
	assert_eq!(pi.read(&settled(true)).lines, [command("stats", "get_session_stats")]);
	assert_eq!(pi.read(&cleared(&["two"])).lines, [sent(2, "two")]);
	assert_eq!(pi.read(&disposed(2, "started")).lines, [sent(3, "three")]);
}

/// A cancel while Pi is idle reaches no work, so a prompt Pi starts after
/// it runs, and the steers kept go in even when the first starts nothing.
#[test]
fn a_kept_steer_that_starts_nothing_lets_the_next_go_in() {
	let mut pi = steering(&[("two", "two"), ("three", "three")]);
	pi.cancel();
	pi.read(&cleared(&["two", "three"]));
	let settled = pi.read(&settled(true));
	assert_eq!(settled.lines.last(), Some(&sent(2, "two")));
	let refused = json!({"id": "prompt-2", "type": "response", "command": "prompt", "success": false, "error": "busy"});
	let out = read(&mut pi, refused);
	assert!(matches!(&out.events[..], [Event::Refused(2, _)]));
	assert_eq!(out.lines, [sent(3, "three")]);
	pi.cancel();
	let started = pi.read(&disposed(3, "started"));
	assert_eq!(taken(&started), [3]);
	assert!(started.lines.is_empty(), "the cancel reached no work");
	assert!(pi.read(&cleared(&[])).lines.is_empty());
	assert!(pi.read(START).lines.is_empty());
}

/// A close takes Pi's queue back and aborts, and once Pi settles each steer
/// it did not insert is refused as cancelled. A steer Pi had drawn into its
/// work is taken.
#[test]
fn a_close_refuses_what_pi_has_not_inserted() {
	let mut pi = steering(&[("drawn", "drawn"), ("two", "two")]);
	assert_eq!(pi.prompt(4, "three").lines, [sent(4, "three")]);
	let closed = pi.close();
	assert!(closed.events.is_empty(), "Pi may still insert them");
	assert_eq!(
		closed.lines,
		[command("clear", "clear_queue"), command("abort", "abort")]
	);
	pi.read(&queue(&["two", "three"]));
	assert_eq!(pi.read(&disposed(4, "queued")).lines, [command("clear", "clear_queue")]);
	assert_eq!(taken(&pi.read(&inserted("drawn"))), [2]);
	pi.read(&cleared(&["two"]));
	pi.read(&cleared(&["three"]));
	let settled = pi.read(&settled(true));
	assert_eq!(refused(&settled), [3, 4]);
	assert_eq!(
		settled.lines,
		[command("stats", "get_session_stats")],
		"nothing goes in again"
	);
}

/// Work a prompt starts as the session closes is aborted.
#[test]
fn work_a_prompt_starts_as_the_session_closes_stops() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	pi.prompt(1, "first");
	pi.close();
	pi.read(&cleared(&[]));
	let started = pi.read(&disposed(1, "started"));
	assert_eq!(taken(&started), [1]);
	assert_eq!(started.lines, [command("abort", "abort")]);
}

/// A close while Pi is idle refuses each prompt waiting to go in once Pi
/// has answered the one it was given.
#[test]
fn a_close_while_idle_refuses_what_waits() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	pi.prompt(1, "first");
	pi.prompt(2, "second");
	let closed = pi.close();
	assert!(closed.events.is_empty(), "prompt 1 is still Pi's to answer");
	assert!(pi.read(&cleared(&[])).events.is_empty());
	let busy = json!({"id": "prompt-1", "type": "response", "command": "prompt", "success": false, "error": "busy"});
	let out = read(&mut pi, busy);
	assert!(
		matches!(&out.events[..], [Event::Refused(1, _), Event::Refused(2, _)]),
		"{:?}",
		out.events
	);
	assert_eq!(refused(&out), [2]);
}

/// A steer Pi gives back while work an extension started is under way goes
/// in again once Pi settles, because that work may yet draw it.
#[test]
fn a_steer_given_back_waits_for_pi_to_settle() {
	let mut pi = steering(&[("two", "two")]);
	assert_eq!(
		pi.read(&settled(false)).lines,
		[command("stats", "get_session_stats"), command("clear", "clear_queue")]
	);
	pi.read(START);
	assert!(pi.read(&cleared(&["two"])).lines.is_empty());
	assert_eq!(pi.read(&settled(false)).lines.last(), Some(&sent(2, "two")));
}

/// A steer Pi queues as its work settles waits in an idle Pi, so the plug
/// takes it back and gives it again.
#[test]
fn a_steer_queued_as_the_work_settles_goes_in_again() {
	let mut pi = steering(&[]);
	assert_eq!(pi.prompt(2, "two").lines, [sent(2, "two")]);
	assert_eq!(pi.read(&settled(false)).lines, [command("stats", "get_session_stats")]);
	pi.read(&queue(&["two"]));
	assert_eq!(pi.read(&disposed(2, "queued")).lines, [command("clear", "clear_queue")]);
	assert_eq!(pi.read(&cleared(&["two"])).lines, [sent(2, "two")]);
}

/// The user message of the prompt that started work can be too long to read
/// whole, and a steer Pi inserts after it is still taken.
#[test]
fn a_steer_after_a_starting_prompt_too_long_to_read_is_taken() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	pi.prompt(1, "first");
	pi.read(&disposed(1, "started"));
	pi.read(START);
	let mut scanner = Scanner::default();
	scanner.feed(inserted("first").as_bytes());
	assert!(pi.skipped(&scanner.finish()).is_some());
	pi.prompt(2, "two");
	pi.read(&queue(&["two"]));
	pi.read(&disposed(2, "queued"));
	assert_eq!(taken(&pi.read(&inserted("two"))), [2]);
}

/// A message too long to read is taken as the starting prompt's, so when it
/// was another message, the starting prompt's own then takes nothing, and a
/// queued steer's insert is still taken.
#[test]
fn a_skipped_message_that_was_not_the_starting_prompt_takes_no_steer() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	pi.prompt(1, "first");
	pi.read(&disposed(1, "started"));
	pi.read(START);
	pi.prompt(2, "two");
	pi.read(&queue(&["two"]));
	pi.read(&disposed(2, "queued"));
	let mut scanner = Scanner::default();
	scanner.feed(
		json!({"type": "message_start", "message": {"role": "assistant"}})
			.to_string()
			.as_bytes(),
	);
	assert!(pi.skipped(&scanner.finish()).is_some());
	assert_eq!(taken(&pi.read(&inserted("first"))), Vec::<u64>::new());
	assert_eq!(taken(&pi.read(&inserted("two"))), [2]);
}
