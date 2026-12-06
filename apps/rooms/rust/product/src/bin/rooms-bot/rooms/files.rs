//! A directory standing in for a session, so process tests can drive the bot
//! through the [`Rooms`] seam, inject every outcome a session can give, and
//! count every send. Only a build with the `test-support` feature has it.
//!
//! - `inbox.jsonl` holds the event rows a test appends. `at` orders them and
//!   gives each its cursor, `e` and `at` in hexadecimal, so cursors do not sort
//!   the way their numbers do. A read returns at most [`BATCH`] events.
//! - `outbox.jsonl` holds every committed line, once per operation. It is
//!   also activity's echo of each line: [`Rooms::echoed`] finds a line there
//!   by its operation, unless `echo-fault` exists, which makes every echo
//!   unknowable, or `restarted` while it holds that word, which makes each
//!   echo read as a restarted session's.
//! - `receipts.json` holds the receipts, as `receipts` describes. An
//!   operation sent again at its base is answered from its receipt, and at
//!   another base it is refused, and a look at it there finds nothing applied.
//! - `workspace.json` holds the revision a send is based on and the fence.
//!   A committed line moves the revision. Keeping a line changes the
//!   workspace, as a session's adoption does, so it moves both, and so does
//!   a test that writes the file. A send based past the revision is refused,
//!   and one based before the fence answers a conflict and holds nothing.
//! - `calls.jsonl` logs every send, observe, keep, and release call, in order.
//!   `echoes.jsonl` logs each read of activity's echo, apart from it.
//! - `lines.jsonl` holds the lines the conversations hold, numbered in the
//!   order they were said. A say keeps its links, a keep answers its number,
//!   and a rewrite changes the text of a line that is there and is refused
//!   for one that is not. A rewrite posts nothing to `outbox.jsonl`, because
//!   activity names an edit by its line, so its echo is that line holding its
//!   text. The `unnumbered` fault, on a keep, leaves the kept line's number
//!   unknown.
//! - `events-fault`, while it holds `paused`, `revoked`, `denied`, or
//!   `unreachable`, fails every read that way, and `failed-reads` gets one
//!   line for each read it failed.
//! - `send-faults` holds outcomes to inject, one per line. Each send,
//!   observe, keep, or release call takes the first. `refused` (the one
//!   request), `denied` (the access), `unreachable`, `paused`, and `revoked`
//!   fail the call and change nothing. The three access states also set
//!   `events-fault`, so reads fail the same way until it is cleared. On a
//!   send, `pending` posts the line and answers pending, and its receipt runs
//!   until the next look finds it committed, and `uncertain` commits it and
//!   fails uncertain. `lost` holds no receipt and fails uncertain, as
//!   a send the session never received. `late` does the same and parks the
//!   send in `late.jsonl`, and the next call that takes `land` commits every
//!   parked send first, as a send still on its way does. `unknown` commits the line and
//!   leaves its receipt unknown, and `vanished` leaves the receipt unknown
//!   and commits nothing. `conflict` changes the workspace first, as another
//!   member's command can, so the send is fenced out and answers a conflict.
//!   On an observe, `pending` answers pending, and `conflict` answers a
//!   conflict, as for a receipt that says its send committed nothing. A
//!   release answers `executor-running`. On a keep, `unnumbered` keeps the
//!   line and answers no number. `ok` lets a call through.
//! - `files/<token>-<index>` holds the bytes of an attachment a row names. A
//!   fetch writes them as a session's fetch does, span by span through a
//!   hidden sibling, and a stop ends it at its next span.
//! - `open-answers` holds how each direct-message open settles when it is
//!   looked at again, one per line: `opened`, `reused`, `unapplied`,
//!   `released`, `pending`, `unknown`, or a failure as in `send-faults`. Each
//!   look takes the first and is logged in `calls.jsonl` as `settle-open`, and
//!   with none left a look is refused.
//! - `release-answers` holds how each request to give an open's receipt back
//!   is answered, one per line: `released`, `executor-running`, or a failure
//!   as in `send-faults`. Each takes the first and is logged as
//!   `release-open`, and with none left it answers released, as the session
//!   answers for a receipt it does not hold.
//! - `action-answers` holds how each agent's action settles when the session
//!   is asked about it, one per line: `gone`, `kept`, `kept-incomplete`, `unapplied`, `released`,
//!   `pending`, `unknown`, or a failure as in `send-faults`. Each look takes
//!   the first and is logged as `settle-action`, and with none left a look is
//!   refused. Giving an action's receipt back takes from `release-answers` and
//!   is logged as `release-action`.
//! - `hosted-<n>.json` holds each hosted transcript, moved by the changes it is
//!   given, and `control-calls` the calls a reader makes of its controls. The
//!   calls and their faults are in `files/hosting.rs`.
//! - `fetch-faults`: `hang` makes the next fetch of a file never answer until
//!   its stop, `between` makes its write wait at its first read until its
//!   stop, after the sibling is made, and `wait` writes `fetch-asked` and
//!   answers once `fetch-go` exists, or fails after [`GO_WAIT`].
//!   Each fetch is logged as `fetch`.
//! - `held-actions` and `held-opens` hold the operations of the agent's
//!   actions and of direct-message opens whose receipts keep a place, one per
//!   line. They share the receipts' window, so they count against
//!   `MAX_EFFECTS`, and the list of held receipts names them after the
//!   receipts.json lines that keep a place. A look or release that settles
//!   one drops it.
//! - `held-answers` holds how each list of held receipts is answered, and
//!   `holder-answers` how each ask of whose receipt an operation is, one per
//!   line: a failure as in `send-faults`, `ok` to answer, or for a list
//!   `wait`, which writes `held-asked` and answers once `held-go` exists,
//!   or fails after [`GO_WAIT`]. An ask answering `nobody` has no holder.
//!   Each takes the first, and with none left the list lists and the ask
//!   answers this access.
//!
//! ```text
//! {"at":1,"conversation":"c1","kind":"direct","text":"hi"}
//! {"at":2,"conversation":"r1","kind":"room","sender":"ann","text":"x","mentions":{"member":true}}
//! {"at":3,"conversation":"r1","kind":"room","notice":true}
//! {"at":4,"gap":true}
//! {"at":5,"unavailable":true}
//! {"at":6,"unreadable":true}
//! ```
//!
//! `sender` is `own`, `room`, or a nickname, and a direct row leaves it out
//! for the other person. `revised` marks an edit. `unreadable` stands for a row
//! whose cursor reads and whose event does not.
mod book;
mod calls;
mod hosting;
mod inbox;
mod lines;
mod receipts;
mod window;

use super::{
	ActionSettled, Attachment, Base, Batch, Body, Called, Change, ConversationId, Cursor, Does, Echo, Handback, Handle,
	Hosted, Incoming, Kind, Line, LineLink, Live, Mentions, OpenSettled, Outcome, Outgoing, Rooms, RoomsError,
	RoomsErrorKind, Sender, Share, Standing, Wait,
};
use serde::{Deserialize, Serialize};
use std::{
	io::Write,
	path::{Path, PathBuf},
	time::Duration,
};
use tokio::time::{Instant, sleep};

const POLL: Duration = Duration::from_millis(20);
/// How long a waiting read lasts before it returns an empty batch.
const WAIT: Duration = Duration::from_secs(5);
/// How long a `wait` answer waits for its go file (`held-go`, `fetch-go`)
/// before it fails, so a test that never writes the file ends.
const GO_WAIT: Duration = Duration::from_secs(30);
/// The most events one read returns.
pub const BATCH: usize = 64;

pub struct Files {
	directory: PathBuf,
	/// When set, each span a fetch reads waits for a permit here, after the
	/// fetch made its sibling, so a test holds a write between its steps.
	fetch_gate: Option<std::rc::Rc<tokio::sync::Notify>>,
}

/// The workspace's revision and the revision its last change was made at.
#[derive(Clone, Copy, Default, Serialize, Deserialize)]
pub struct Workspace {
	pub revision: u64,
	pub fence: u64,
}

#[derive(Serialize, Deserialize)]
struct Sent {
	operation: String,
	conversation: String,
	text: String,
}

fn unreachable(error: impl ToString) -> RoomsError {
	RoomsError::new(RoomsErrorKind::Unreachable, error)
}

fn failure(name: &str) -> Option<RoomsError> {
	if name == "paced" {
		// Pacing proves nothing was dispatched, and advises a wait.
		return Some(RoomsError {
			retry_after: Some(Duration::from_millis(1)),
			refused_before_dispatch: true,
			..RoomsError::new(RoomsErrorKind::Unreachable, "the stand-in injected paced")
		});
	}
	if name == "too-large" {
		// An admission refusal, such as a request too large for the work
		// allowance, also proves nothing was dispatched.
		return Some(RoomsError {
			refused_before_dispatch: true,
			..RoomsError::new(RoomsErrorKind::Refused, "the stand-in injected too-large")
		});
	}
	let kind = match name {
		"refused" => RoomsErrorKind::Refused,
		"denied" => RoomsErrorKind::Denied,
		"paused" => RoomsErrorKind::Paused,
		"revoked" => RoomsErrorKind::Revoked,
		"unreachable" => RoomsErrorKind::Unreachable,
		_ => return None,
	};
	Some(RoomsError::new(kind, format!("the stand-in injected {name}")))
}

fn rows<T: serde::de::DeserializeOwned>(path: &Path) -> Result<Vec<T>, RoomsError> {
	let text = match std::fs::read_to_string(path) {
		Ok(text) => text,
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
		Err(error) => return Err(unreachable(error)),
	};
	// A writer may be mid-append, so an unfinished last line is not a row yet.
	let complete = text.rsplit_once('\n').map_or("", |(complete, _)| complete);
	complete
		.lines()
		.filter(|line| !line.trim().is_empty())
		.map(|line| serde_json::from_str(line).map_err(unreachable))
		.collect()
}

fn append(path: &Path, row: &impl Serialize) -> Result<(), RoomsError> {
	let mut bytes = serde_json::to_vec(row).map_err(unreachable)?;
	bytes.push(b'\n');
	std::fs::OpenOptions::new()
		.create(true)
		.append(true)
		.open(path)
		.and_then(|mut file| file.write_all(&bytes).and_then(|()| file.sync_all()))
		.map_err(unreachable)
}

/// The cursor after the row at `at`.
pub fn cursor(at: u64) -> Cursor {
	Cursor::new(format!("e{at:x}")).unwrap_or_default()
}

fn position(cursor: &Cursor) -> Result<u64, RoomsError> {
	match cursor.as_str() {
		"" => Ok(0),
		text => text
			.strip_prefix('e')
			.and_then(|hex| u64::from_str_radix(hex, 16).ok())
			.ok_or_else(|| RoomsError::new(RoomsErrorKind::Refused, "the stand-in never wrote this cursor")),
	}
}

impl Files {
	pub fn open(directory: &Path) -> Self {
		Self {
			directory: directory.to_owned(),
			fetch_gate: None,
		}
	}

	/// The session in `directory`, whose fetches wait for a permit from `gate`
	/// for each span.
	#[cfg(test)]
	pub fn gated(directory: &Path, gate: std::rc::Rc<tokio::sync::Notify>) -> Self {
		Self {
			directory: directory.to_owned(),
			fetch_gate: Some(gate),
		}
	}

	/// Take the next injected send outcome. A fault that is a state of the
	/// access also leaves reads failing that way, as a real session whose
	/// access changed would, until a test clears `events-fault`.
	fn next_fault(&self) -> Result<Option<String>, RoomsError> {
		let fault = self.take("send-faults")?;
		if let Some(name) = fault
			.as_deref()
			.filter(|name| matches!(*name, "paused" | "revoked" | "denied"))
		{
			std::fs::write(self.directory.join("events-fault"), name).map_err(unreachable)?;
		}
		Ok(fault)
	}

	/// Take the first line of the file `name`, or none when it holds none.
	fn take(&self, name: &str) -> Result<Option<String>, RoomsError> {
		let path = self.directory.join(name);
		let text = match std::fs::read_to_string(&path) {
			Ok(text) => text,
			Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
			Err(error) => return Err(unreachable(error)),
		};
		let mut lines = text.lines().filter(|line| !line.trim().is_empty());
		let Some(first) = lines.next() else {
			return Ok(None);
		};
		let rest: String = lines.map(|line| format!("{line}\n")).collect();
		std::fs::write(&path, rest).map_err(unreachable)?;
		Ok(Some(first.trim().to_owned()))
	}

	/// The operations the file `name` (`held-actions` or `held-opens`) says
	/// keep a place.
	fn listed(&self, name: &str) -> Result<Vec<String>, RoomsError> {
		match std::fs::read_to_string(self.directory.join(name)) {
			Ok(text) => Ok(text
				.lines()
				.filter(|line| !line.trim().is_empty())
				.map(str::to_owned)
				.collect()),
			Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
			Err(error) => Err(unreachable(error)),
		}
	}

	/// The operations of the agent's actions and opens, whose receipts keep a
	/// place in the same window as the lines'.
	fn places(&self) -> Result<Vec<String>, RoomsError> {
		let mut places = self.listed("held-actions")?;
		places.extend(self.listed("held-opens")?);
		Ok(places)
	}

	/// Drop `operation` from the file `name`, whose receipt keeps no place now.
	fn free(&self, name: &str, operation: &str) -> Result<(), RoomsError> {
		let rest: String = self
			.listed(name)?
			.into_iter()
			.filter(|held| held != operation)
			.map(|held| format!("{held}\n"))
			.collect();
		std::fs::write(self.directory.join(name), rest).map_err(unreachable)
	}

	fn sent(&self) -> Result<Vec<Sent>, RoomsError> {
		rows(&self.directory.join("outbox.jsonl"))
	}

	/// The operation of every line posted, which activity echoes, in order.
	#[cfg(test)]
	pub fn posted(&self) -> Result<Vec<String>, RoomsError> {
		Ok(self.sent()?.into_iter().map(|sent| sent.operation).collect())
	}

	fn workspace(&self) -> Result<Workspace, RoomsError> {
		match std::fs::read(self.directory.join("workspace.json")) {
			Ok(bytes) => serde_json::from_slice(&bytes).map_err(unreachable),
			Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Workspace::default()),
			Err(error) => Err(unreachable(error)),
		}
	}

	/// Move the revision, and the fence with it when the workspace changed.
	fn moved(&self, changed: bool) -> Result<(), RoomsError> {
		let mut workspace = self.workspace()?;
		workspace.revision += 1;
		if changed {
			workspace.fence = workspace.revision;
		}
		let staged = self.directory.join("workspace.json.next");
		std::fs::write(&staged, serde_json::to_vec(&workspace).map_err(unreachable)?)
			.and_then(|()| std::fs::rename(&staged, self.directory.join("workspace.json")))
			.map_err(unreachable)
	}

	/// Write `asked`, then answer once `go` exists, or fail after [`GO_WAIT`].
	async fn wait_for(&self, asked: &str, go: &str) -> Result<(), RoomsError> {
		std::fs::write(self.directory.join(asked), "").map_err(unreachable)?;
		let ends = Instant::now() + GO_WAIT;
		while !self.directory.join(go).exists() {
			if Instant::now() >= ends {
				return Err(unreachable(format!("{go} never appeared")));
			}
			sleep(POLL).await;
		}
		Ok(())
	}
}

/// The nickname the stand-in session gives this member in every conversation.
const OWN_NICK: &str = "bot";

impl Rooms for Files {
	fn requires_direct_scope(&self) -> bool {
		false
	}
	async fn events(&self, after: &Cursor, wait: Wait) -> Result<Batch, RoomsError> {
		let ends = Instant::now() + WAIT;
		loop {
			let batch = self.read(after)?;
			if wait == Wait::Poll || batch.cursor != *after || Instant::now() >= ends {
				return Ok(batch);
			}
			sleep(POLL).await;
		}
	}

	async fn base(&self) -> Result<Base, RoomsError> {
		Ok(Base(self.workspace()?.revision))
	}

	async fn send(&self, line: &Outgoing<'_>, base: Base) -> Result<Outcome, RoomsError> {
		self.send_line(line, base)
	}

	async fn observe(&self, line: &Outgoing<'_>, base: Base) -> Result<Outcome, RoomsError> {
		self.observe_line(line, base)
	}

	async fn keep(&self, line: &Outgoing<'_>, base: Base) -> Result<Option<u64>, RoomsError> {
		self.keep_line(line, base)
	}

	async fn release(&self, line: &Outgoing<'_>, base: Base) -> Result<Handback, RoomsError> {
		self.release_line(line, base)
	}

	/// Activity's echo: a say's operation in the outbox, or the line a rewrite
	/// names holding its text. The stand-in keeps no cursor for a line it
	/// committed, so `after` narrows nothing.
	async fn own_nick(&self, _conversation: &ConversationId) -> Result<Option<String>, RoomsError> {
		Ok(Some(OWN_NICK.to_owned()))
	}

	async fn echoed(&self, line: &Outgoing<'_>, _after: &Cursor) -> Result<Echo, RoomsError> {
		self.log_echo(line)?;
		match std::fs::read_to_string(self.directory.join("echo-fault")) {
			Ok(fault) if fault.trim() == "restarted" => return Ok(Echo::Restarted),
			Ok(_) => return Ok(Echo::Unknowable),
			Err(_) => {}
		}
		let conversation = line.conversation.as_str();
		let posted = match line.does {
			Does::Say { .. } => self
				.sent()?
				.iter()
				.any(|sent| sent.operation == line.operation && sent.conversation == conversation),
			Does::Rewrite { line: number } => self
				.book()?
				.iter()
				.any(|held| held.number == *number && held.conversation == conversation && held.text == line.text),
		};
		Ok(if posted { Echo::Found } else { Echo::NotFound })
	}

	async fn fetch(
		&self,
		attachment: &Attachment,
		destination: &Path,
		stop: impl Future<Output = ()>,
	) -> Result<u64, RoomsError> {
		use rooms_services::session::attached::{Error as ViewError, write_file};
		self.log_action("fetch", &attachment.name)?;
		let mut stop = std::pin::pin!(stop);
		// Whether each read waits for the stop alone.
		let answered = async {
			match self.take("fetch-faults")?.as_deref() {
				Some("hang") => std::future::pending().await,
				Some("wait") => self.wait_for("fetch-asked", "fetch-go").await.map(|()| false),
				Some("between") => Ok(true),
				_ => Ok(false),
			}
		};
		let between = tokio::select! {
			biased;
			() = &mut stop => return Err(RoomsError::new(RoomsErrorKind::Unreachable, ViewError::Cancelled)),
			answered = answered => answered?,
		};
		let source = self
			.directory
			.join("files")
			.join(format!("{}-{}", attachment.token, attachment.index));
		let bytes = std::fs::read(&source).map_err(|error| RoomsError::new(RoomsErrorKind::Refused, error))?;
		let read = |offset: u64, length: usize| {
			let span = usize::try_from(offset)
				.ok()
				.and_then(|start| bytes.get(start..start.checked_add(length)?))
				.map(<[u8]>::to_vec)
				.ok_or_else(|| ViewError::Input(format!("no span of {length} bytes at {offset}")));
			let gate = self.fetch_gate.clone();
			async move {
				if between {
					std::future::pending::<()>().await;
				}
				if let Some(gate) = gate {
					gate.notified().await;
				}
				span
			}
		};
		match write_file(destination, bytes.len(), read, stop).await {
			Ok(()) => Ok(bytes.len() as u64),
			Err(ViewError::Exists(_)) => Err(RoomsError::new(RoomsErrorKind::Exists, "the file is already saved")),
			Err(error @ ViewError::Cancelled) => Err(RoomsError::new(RoomsErrorKind::Unreachable, error)),
			Err(error) => Err(RoomsError::new(RoomsErrorKind::Refused, error)),
		}
	}

	/// By default the stand-in's one access sent everything in it.
	async fn holder(&self, _operation: &str) -> Result<super::Holder, RoomsError> {
		let answer = self.take("holder-answers")?;
		if answer.as_deref() == Some("nobody") {
			return Ok(super::Holder::Nobody);
		}
		if let Some(error) = answer.as_deref().and_then(failure) {
			return Err(error);
		}
		Ok(super::Holder::Mine)
	}

	async fn held(&self) -> Result<Vec<String>, RoomsError> {
		let answer = self.take("held-answers")?;
		if answer.as_deref() == Some("wait") {
			self.wait_for("held-asked", "held-go").await?;
		}
		if let Some(error) = answer.as_deref().and_then(failure) {
			return Err(error);
		}
		let mut held = window::keeping(&receipts::read(&self.directory)?)?;
		held.extend(self.places()?);
		Ok(held)
	}

	async fn settle_open(
		&self,
		operation: &str,
		base: Base,
		introduction: &rooms_services::session::attached::Introduction,
	) -> Result<OpenSettled, RoomsError> {
		self.log_open("settle-open", operation, base, introduction)?;
		let answer = self.take("open-answers")?;
		if let Some(error) = answer.as_deref().and_then(failure) {
			return Err(error);
		}
		let conversation = format!("direct-{}", introduction.peer);
		let settled = match answer.as_deref() {
			Some("opened") => OpenSettled::Opened(conversation),
			Some("reused") => OpenSettled::Reused(conversation),
			Some("unapplied") => OpenSettled::Unapplied,
			Some("released") => OpenSettled::Released,
			Some("pending") => return Ok(OpenSettled::Pending),
			Some("unknown") => return Ok(OpenSettled::Unknown),
			_ => {
				return Err(RoomsError::new(
					RoomsErrorKind::Refused,
					"the stand-in has no answer for this open",
				));
			}
		};
		self.free("held-opens", operation)?;
		Ok(settled)
	}

	async fn release_open(
		&self,
		operation: &str,
		base: Base,
		introduction: &rooms_services::session::attached::Introduction,
	) -> Result<Handback, RoomsError> {
		self.log_open("release-open", operation, base, introduction)?;
		let answer = self.take("release-answers")?;
		if let Some(error) = answer.as_deref().and_then(failure) {
			return Err(error);
		}
		released(answer.as_deref(), || self.free("held-opens", operation))
	}

	async fn settle_action(&self, operation: &str) -> Result<ActionSettled, RoomsError> {
		self.log_action("settle-action", operation)?;
		let answer = self.take("action-answers")?;
		if let Some(error) = answer.as_deref().and_then(failure) {
			return Err(error);
		}
		let settled = match answer.as_deref() {
			Some("gone") => ActionSettled::Gone,
			Some("kept") => ActionSettled::Kept(Standing::Whole),
			Some("kept-incomplete") => ActionSettled::Kept(Standing::Partial),
			Some("unapplied") => ActionSettled::Unapplied,
			Some("released") => ActionSettled::Released,
			_ => return unsettled_action(answer.as_deref()),
		};
		self.free("held-actions", operation)?;
		Ok(settled)
	}

	async fn release_action(&self, operation: &str) -> Result<Handback, RoomsError> {
		self.log_action("release-action", operation)?;
		let answer = self.take("release-answers")?;
		if let Some(error) = answer.as_deref().and_then(failure) {
			return Err(error);
		}
		released(answer.as_deref(), || self.free("held-actions", operation))
	}
	async fn host<K: Live>(&self, state: &K, share: &Share) -> Result<Hosted, RoomsError> {
		self.host_object(state, share).await
	}
	async fn open<K: Live>(
		&self,
		state: &K,
		under: Option<(Handle, rooms_application::live::Held)>,
	) -> Result<Handle, RoomsError> {
		self.open_object(state, under).await
	}
	async fn link(
		&self,
		parent: Handle,
		number: rooms_application::live::Held,
		target: Handle,
	) -> Result<(), RoomsError> {
		self.link_object(parent, number, target).await
	}
	async fn share<K: Live>(
		&self,
		handle: Handle,
		share: &Share,
		named: Option<&super::ShareName>,
	) -> Result<super::Shared, RoomsError> {
		self.share_object::<K>(handle, share, named)
			.await
			.map(|link| super::Shared {
				id: rooms_application::live::hosting::ShareId(handle.object.0),
				link,
			})
	}
	async fn withdraw(&self, handle: Handle) -> Result<(), RoomsError> {
		self.withdraw_object(handle)
	}
	async fn change<K: Live>(&self, handle: Handle, change: &K::Change) -> Result<(), RoomsError> {
		self.change_object::<K>(handle, change).await
	}
	async fn called(&self) -> Called {
		self.next_call().await
	}
	async fn settle(&self, called: &Called, outcome: Result<(), &str>) -> Result<(), RoomsError> {
		self.settle_call(called, outcome)
	}
}

/// A release's answer: `executor-running` keeps the receipt, and `released`
/// or no answer gives it back and frees its place, as the session answers
/// for a receipt it holds with no running work or does not hold at all.
fn released(answer: Option<&str>, free: impl FnOnce() -> Result<(), RoomsError>) -> Result<Handback, RoomsError> {
	match answer {
		Some("executor-running") => Ok(Handback::Running),
		Some("released") | None => {
			free()?;
			Ok(Handback::Taken)
		}
		Some(other) => Err(RoomsError::new(
			RoomsErrorKind::Refused,
			format!("the stand-in has no release answer {other}"),
		)),
	}
}

/// An action's look that leaves its receipt where it is.
fn unsettled_action(answer: Option<&str>) -> Result<ActionSettled, RoomsError> {
	match answer {
		Some("pending") => Ok(ActionSettled::Pending),
		Some("unknown") => Ok(ActionSettled::Unknown),
		_ => Err(RoomsError::new(
			RoomsErrorKind::Refused,
			"the stand-in has no answer for this action",
		)),
	}
}

#[cfg(test)]
mod tests;
