//! In-host access to the private continuation fields of the Loam workspace.
use super::{Session, content::refuse, executor::Writer, records, retained};
use glowcap::{
	Argument, Ref, Result,
	loam::{Call, Invocation, Requirement},
};
use rooms_application::content::{
	permissions::Permission,
	session::{
		records::continuation::{Attempt, Key, Outcome, Peer, Refusal, Retry, Route},
		workspace,
	},
};
use rooms_glowcap::client::{
	Deadline, Tasks,
	direct::continuation::{OFFER, Offer, RETIRE, read_retirement},
};
use std::{
	cell::{Cell, RefCell},
	num::NonZeroU64,
};

mod dispatch;
pub(super) use dispatch::{HANDOFF, LOOKUP, invoke_redemption};

pub(super) const VERB: &str = "own-direct-continuation";

pub(super) const RECEIVE: &str = "receive-private-direct-continuation";

pub(super) enum PeerUpdate {
	Offer(Offer),
	Retire([u8; 32]),
}

pub(super) struct Received {
	pub(super) origin: super::InboxOrigin,
	pub(super) sender: glowcap::Session,
	pub(super) update: PeerUpdate,
}

enum Work {
	Receive(Received),
	Redemption(Box<dispatch::Pending>),
	Keys([u8; 33], Route),
	Read(Key, Route),
	Stage(Key, NonZeroU64, Attempt),
	Settle(Key, Attempt, Outcome),
	Retire(Key),
}

enum Done {
	Keys(Vec<Key>),
	Read(Box<Retry>),
	Missing,
	Write,
}

struct Pending {
	number: i64,
	work: Option<Work>,
	result: Option<Done>,
}

/// The serialized root writer owns one typed request. Only its number and the
/// private root witness cross the Loam call boundary.
#[derive(Default)]
pub(super) struct Mailbox {
	next: Cell<i64>,
	pending: RefCell<Option<Pending>>,
}

struct Waiting<'a> {
	mailbox: &'a Mailbox,
	number: i64,
}
impl Drop for Waiting<'_> {
	fn drop(&mut self) {
		let mut pending = self.mailbox.pending.borrow_mut();
		if pending.as_ref().is_some_and(|row| row.number == self.number) {
			*pending = None;
		}
	}
}

impl Mailbox {
	fn submit(&self, work: Work) -> Result<Waiting<'_>> {
		let mut pending = self.pending.borrow_mut();
		if pending.is_some() {
			return Err(refuse("a direct continuation operation already holds the writer"));
		}
		let number = self
			.next
			.get()
			.checked_add(1)
			.ok_or_else(|| refuse("direct continuation operations exhausted"))?;
		self.next.set(number);
		*pending = Some(Pending {
			number,
			work: Some(work),
			result: None,
		});
		Ok(Waiting { mailbox: self, number })
	}
}

impl Writer {
	pub(super) async fn receive_peer_update(
		&self,
		origin: &super::InboxOrigin,
		sender: Option<glowcap::Session>,
		verb: &str,
		args: &[Argument],
	) -> Result<Argument> {
		let (selected, inbox) = origin.installed().ok_or_else(|| refuse("direct inbox required"))?;
		let selection = serde_json::to_string(selected).map_err(|_| refuse("invalid direct inbox selection"))?;
		let sender = sender.ok_or_else(|| refuse("direct continuation requires a peer session"))?;
		let update = match verb {
			OFFER => Offer::decode(args).map(PeerUpdate::Offer),
			RETIRE => read_retirement(args).map(PeerUpdate::Retire),
			_ => None,
		}
		.ok_or_else(|| refuse("invalid direct continuation update"))?;
		let _guard = self.mutation_guard().await;
		let waiting = self.continuation.submit(Work::Receive(Received {
			origin: origin.clone(),
			sender,
			update,
		}))?;
		self.host
			.send(
				origin.source(),
				RECEIVE,
				&[
					self.root()?.into(),
					selection.into(),
					inbox.clone().into(),
					waiting.number.into(),
				],
			)
			.await
	}

	async fn with_continuation(&self, work: Work) -> Result<Done> {
		let _guard = self.mutation_guard().await;
		let root = self.root()?;
		let waiting = self.continuation.submit(work)?;
		self.host
			.send(&root, VERB, &[Argument::Reference(root.clone()), waiting.number.into()])
			.await?;
		// A write's result is consumed only after the Loam call confirms commit.
		self.continuation
			.pending
			.borrow_mut()
			.as_mut()
			.filter(|row| row.number == waiting.number)
			.and_then(|row| row.result.take())
			.ok_or_else(|| refuse("direct continuation operation returned no result"))
	}
}

impl<P: Tasks + Deadline + Clone + 'static> Session<P> {
	/// Look up the admitted original grant's private turn identities. The
	/// workspace can recover its turns without replaying their public lines.
	pub async fn direct_continuation_keys(&self, grant: [u8; 33], route: Route) -> Result<Vec<Key>> {
		match self.state.writer.with_continuation(Work::Keys(grant, route)).await? {
			Done::Keys(keys) => Ok(keys),
			_ => Err(refuse("direct continuation operation returned no identities")),
		}
	}

	/// Read privately after verifying the current route. A replacement inbox
	/// must learn which credential is active before it can stage another move.
	pub async fn direct_continuation(&self, key: Key, route: Route) -> Result<Option<Retry>> {
		match self.state.writer.with_continuation(Work::Read(key, route)).await? {
			Done::Read(retry) => Ok(Some(*retry)),
			Done::Missing => Ok(None),
			_ => Err(refuse("direct continuation operation returned no credential")),
		}
	}

	/// Commit the exact operation and successor before dialing or sending.
	pub async fn stage_direct_continuation(&self, key: Key, generation: NonZeroU64, attempt: Attempt) -> Result<()> {
		self.state
			.writer
			.with_continuation(Work::Stage(key, generation, attempt))
			.await?;
		Ok(())
	}

	/// Apply only an authenticated issuer result for the exact staged attempt.
	pub async fn settle_direct_continuation(&self, key: Key, attempt: Attempt, outcome: Outcome) -> Result<bool> {
		let result = self
			.state
			.writer
			.with_continuation(Work::Settle(key, attempt, outcome))
			.await?;
		Ok(matches!(result, Done::Write))
	}

	pub async fn retire_direct_continuation(&self, key: Key) -> Result<()> {
		self.state.writer.with_continuation(Work::Retire(key)).await?;
		Ok(())
	}
}

pub(super) fn requirement(input: Invocation<'_>, root: &Ref) -> Result<Requirement> {
	retained::authorize(input, root)?;
	operation(input.args)?;
	Requirement::new(&[Permission::ManageCustody.key()], &[])
}

fn operation(args: &[Argument]) -> Result<i64> {
	let [Argument::Reference(_), Argument::Integer(number)] = args else {
		return Err(refuse("private direct continuation operation required"));
	};
	Ok(*number)
}

pub(super) fn invoke(
	call: &mut Call<'_>,
	input: Invocation<'_>,
	writer: &Writer,
	now: impl FnOnce() -> Result<u64>,
) -> Result<Argument> {
	let root = writer.root()?;
	retained::authorize(input, &root)?;
	if call.source()? != root {
		return Err(refuse("private session root required"));
	}
	let number = operation(input.args)?;
	let work = writer
		.continuation
		.pending
		.borrow_mut()
		.as_mut()
		.filter(|row| row.number == number)
		.and_then(|row| row.work.take())
		.ok_or_else(|| refuse("direct continuation operation retired"))?;
	let mut record = records::decode(input)?;
	let result = match work {
		Work::Keys(grant, route) => {
			let (peer, _) = installed(&record.intent, route)?;
			Done::Keys(record.continuations.keys_for_peer(&grant, &peer, now()?))
		}
		Work::Read(key, route) => {
			let (peer, _) = installed(&record.intent, route)?;
			match record.continuations.retry(&key, &peer, route, now()?) {
				Ok(retry) => Done::Read(Box::new(retry)),
				Err(Refusal::Absent) => Done::Missing,
				Err(error) => return Err(failed(error)),
			}
		}
		Work::Settle(key, attempt, outcome) => match record.continuations.settle(&key, &attempt, outcome) {
			Ok(changed) => {
				if changed {
					records::replace(call, input, &mut record)?;
				}
				Done::Write
			}
			Err(Refusal::Absent) => Done::Missing,
			Err(error) => return Err(failed(error)),
		},
		work => {
			change(work, &mut record).map_err(failed)?;
			records::replace(call, input, &mut record)?;
			Done::Write
		}
	};
	if let Some(row) = writer
		.continuation
		.pending
		.borrow_mut()
		.as_mut()
		.filter(|row| row.number == number)
	{
		row.result = Some(result);
	}
	Ok(Argument::Void)
}

pub(super) fn take_peer_update(writer: &Writer, number: i64, actual: &Ref) -> Result<Received> {
	let mut pending = writer.continuation.pending.borrow_mut();
	let row = pending
		.as_mut()
		.filter(|row| row.number == number)
		.ok_or_else(|| refuse("direct continuation update retired"))?;
	if !matches!(&row.work, Some(Work::Receive(received)) if received.origin.is_open() && received.origin.source() == actual)
	{
		return Err(refuse("original direct callback required"));
	}
	let Some(Work::Receive(received)) = row.work.take() else {
		unreachable!()
	};
	Ok(received)
}

pub(super) fn installed(intent: &workspace::Intent, route: Route) -> Result<(Peer, &workspace::Id)> {
	intent
		.conversations
		.as_slice()
		.iter()
		.find_map(|row| match row {
			workspace::Conversation::Direct(row)
				if row.installed_access() == Some(route.access) && row.inbox == Some(route.inbox) =>
			{
				Peer::of(row).map(|peer| (peer, &row.id))
			}
			_ => None,
		})
		.ok_or_else(|| refuse("direct continuation route is no longer installed"))
}

fn change(work: Work, record: &mut records::Record) -> core::result::Result<(), Refusal> {
	match work {
		Work::Stage(key, generation, attempt) => {
			let (peer, conversation) = installed(&record.intent, attempt.route).map_err(|_| Refusal::Conflict)?;
			let conversation = conversation.clone();
			record
				.continuations
				.stage(&key, &peer, generation, attempt, conversation)
		}
		Work::Retire(key) => {
			record.continuations.retire(&key);
			Ok(())
		}
		Work::Receive(..) | Work::Redemption(..) | Work::Keys(..) | Work::Read(..) | Work::Settle(..) => {
			Err(Refusal::Conflict)
		}
	}
}

/// Commit with the user's CloseDirect receipt. Forget admission evidence from
/// before close so a delayed offer cannot restore that turn after reopening.
pub(super) fn close_conversation(record: &mut records::Record, id: &str) {
	record.continuations.retire_conversation(id);
	for origin in record.outgoing.as_mut_slice() {
		if origin.conversation.text().as_str() == Some(id) {
			origin.posting = None;
		}
	}
	for receipt in record.effects.as_mut_slice() {
		if let Some(update) = receipt.outgoing.as_mut()
			&& update.origin.conversation.text().as_str() == Some(id)
		{
			update.origin.posting = None;
		}
	}
}

pub(super) fn failed(refusal: Refusal) -> glowcap::Error {
	refuse(match refusal {
		Refusal::Absent => "direct continuation is absent",
		Refusal::Capacity => "direct continuation custody is full",
		Refusal::Conflict => "direct continuation changed",
	})
}

mod recovery;
pub(super) use recovery::BATCH_MS;
pub use recovery::Recovery;
