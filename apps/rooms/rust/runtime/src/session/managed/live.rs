//! The live objects a session hosts: one table, and the one owner that
//! changes it.
//!
//! A process and a reader each reach the session through an actor. A turn
//! of one may not publish or withdraw a link, so a turn only queues what
//! was asked. The owner applies the queue to the table in the order it was
//! queued, from a task it runs only while something is queued, and then
//! does what the table answers: it sends, ends follows, withdraws links,
//! and refuses calls. A change and what follows from it never interleave
//! with another. A session that gave no access a place runs no task.
//!
//! A process asks at a desk: an actor the session answers to the access
//! that asks to host, behind a view that admits each call under that
//! access. The first to attach at a desk is its process, and it is the
//! connection it attached over: the desk refuses every other, and the
//! process is gone when that connection ends. A request names neither a
//! process nor an access, for where it arrives says both. The table
//! decides each of these, and this module tells it what arrived where.
//!
//! One change is made where it is asked. An access is given its desk in
//! the turn that asks to host, so asking again finds the same desk. That
//! sends nothing and ends nothing. A turn cannot spawn, so the owner keeps
//! a desk ready for each access that may yet host, and one more for an
//! access that takes a place nothing attached at. It makes the desks a turn
//! took apart from the queue, so no request holds them up.
//!
//! A reader's request waits at the head of the queue while the session
//! reads the access of the process that opened what it reaches, so nothing
//! asked after it is applied before it.
//!
//! From the first place on, the session reads the access of every place
//! each time it changes, as one request in the same queue. A pause or a
//! revocation so reaches the table when it happens, in its turn among what
//! was asked.
//!
//! The table holds every handle: a process's access, desk, connection, and
//! inbox, a follower's inbox, a call's answer, a share's link, and the
//! references sends carry. This module keeps no second record of any of
//! them, and it decides nothing the table decides. `access.rs`
//! reads accesses and reviews them when the session changes.
use super::{Membership, State, deferred};
use glowcap::{Argument, Host, Ref, Resolver, Session};
use rooms_application::{
	failure::FailureCode,
	live::{
		hosting::{self, Effects, Hosting, ObjectId, Reach, Refusal, ShareLifetime},
		source::MAX_IN_FLIGHT,
	},
};
use rooms_glowcap::{
	client::{Deadline, Tasks},
	live::{self as wire, FromProcess},
};
use sha2::{Digest, Sha256};
use std::{
	cell::{Cell, RefCell},
	collections::VecDeque,
	marker::PhantomData,
	rc::{Rc, Weak},
};

mod access;
mod actors;
mod continuation;
mod effects;
mod expiry;
mod job;
use access::Found;
pub(super) use access::PERMISSION;
pub(super) use continuation::{Front, Lookup};
use job::{Asker, Connection, Job, Taken};

/// A share's durable publication: the name its link shows, and the reach
/// its actor serves, which a later share by the same name takes over.
struct Published {
	name: String,
	at: Rc<Cell<Reach>>,
}

/// What the table reaches its rows by in this session.
struct Handles<P>(PhantomData<P>);
impl<P: Tasks> hosting::Handles for Handles<P> {
	type Process = Process;
	type Attached = Asking<P>;
	type Inbox = Inbox<P>;
	type Answer = Resolver;
	/// A share's durable publication.
	type Link = Published;
	type Reference = Ref;
	/// The entropy a named share's link is published under.
	type Name = Entropy;
}
type Entropy = [u8; Host::DURABLE_ENTROPY_BYTES];

/// The entropy a share named by `secret` is published under: a hash of it
/// in this domain alone. A link's name shows its entropy, so a process that
/// holds a link cannot name a share to take that link over, for it would
/// need a secret that hashes to it.
fn named_entropy(secret: &[u8; wire::NAME_BYTES]) -> Entropy {
	let hash = Sha256::new_with_prefix(b"rooms live named share\0")
		.chain_update(secret)
		.finalize();
	let mut entropy = [0; Host::DURABLE_ENTROPY_BYTES];
	entropy.copy_from_slice(&hash[..Host::DURABLE_ENTROPY_BYTES]);
	entropy
}
type Table<P> = Hosting<Handles<P>>;
type Out<P> = Effects<Handles<P>>;

struct Process {
	/// The access it hosts under.
	source: Ref,
	desk: Desk,
}

/// Where the process under one access asks. No desk is answered to two
/// accesses, so a view of one that outlives its process reaches nothing.
struct Desk {
	id: u64,
	actor: Ref,
}

/// The one attached at a desk.
struct Asking<P: Tasks> {
	/// Where its calls go.
	inbox: Ref,
	/// The connection it asks over, and the wait for that to end. A process
	/// in this host has neither.
	over: Option<(Session, P::Task)>,
}
impl<P: Tasks> Asking<P> {
	/// Whether what arrived over `from` is this one's.
	fn is(&self, from: Option<&Session>) -> bool {
		match (&self.over, from) {
			(None, None) => true,
			(Some((over, _)), Some(from)) => over.same_connection(from),
			_ => false,
		}
	}
}

/// Where a follower's sends go.
struct Inbox<P: Tasks> {
	to: Ref,
	/// The waits for it to take its sends, as many as the table leaves one
	/// follower unsettled. They end with the follow.
	taking: Rc<deferred::Waits<P>>,
	/// The connection it was asked over, and the wait for that to end, which
	/// lets the follow go. A reader in this host has neither. Both end with
	/// the follow.
	over: Option<(Session, Rc<P::Task>)>,
}
impl<P: Tasks> Clone for Inbox<P> {
	fn clone(&self) -> Self {
		Self {
			to: self.to.clone(),
			taking: self.taking.clone(),
			over: self.over.as_ref().map(|(over, ended)| (over.borrowed(), ended.clone())),
		}
	}
}

pub(super) struct Owner<P: Tasks + Deadline + Clone + 'static> {
	this: Weak<Self>,
	host: Host,
	platform: P,
	state: Weak<State<P>>,
	table: RefCell<Table<P>>,
	fronts: RefCell<continuation::Fronts>,
	asked: RefCell<VecDeque<Job>>,
	/// The one task that applies the queue, while there is a queue.
	applying: Rc<deferred::Waits<P>>,
	/// The one task that rests after a turn gave an access a place.
	stocking: Rc<deferred::Waits<P>>,
	closed: Cell<bool>,
	/// The desks no access was answered, and how many were ever made.
	spare: RefCell<Vec<Desk>>,
	desks: Cell<u64>,
	/// When the table next has something to expire, and the wait for it.
	expiry: RefCell<Option<(u64, P::Task)>>,
	/// What asks for a review each time the session changes, from the first
	/// place on, or why that could not start, as last reported.
	reviewing: RefCell<Option<Result<Membership<P>, String>>>,
}

impl<P: Tasks + Deadline + Clone + 'static> Owner<P> {
	/// Start hosting. This runs outside any turn, where the host spawns.
	pub(super) fn start(state: &Rc<State<P>>) -> glowcap::Result<Rc<Self>> {
		let owner = Rc::new_cyclic(|this| Self {
			this: this.clone(),
			host: state.writer.host.clone(),
			platform: state.platform.clone(),
			state: Rc::downgrade(state),
			table: RefCell::new(Hosting::new(rooms_application::agents::kinds().collect())),
			fronts: RefCell::new(continuation::Fronts::default()),
			asked: RefCell::new(VecDeque::new()),
			applying: deferred::Waits::new(1),
			stocking: deferred::Waits::new(1),
			closed: Cell::new(false),
			spare: RefCell::new(Vec::new()),
			desks: Cell::new(0),
			expiry: RefCell::new(None),
			reviewing: RefCell::new(None),
		});
		owner.stock()?;
		Ok(owner)
	}
	/// Keep a desk ready for each access that may yet host.
	fn stock(&self) -> glowcap::Result<()> {
		let ready = Self::ready(&self.table.borrow());
		let mut spare = self.spare.borrow_mut();
		while spare.len() < ready {
			let id = self.desks.get();
			let actor = self.host.spawn(actors::process(self.this.clone(), id))?;
			self.desks.set(id + 1);
			spare.push(Desk { id, actor });
		}
		Ok(())
	}
	/// The desk of the access `source`, which asks to host. Asking again
	/// answers the same desk. This runs in the asking turn.
	pub(super) fn desk(&self, source: Ref) -> Result<Ref, Refusal> {
		if self.closed.get() {
			return Err(Refusal::Closed);
		}
		let mut table = self.table.borrow_mut();
		let mut spare = self.spare.borrow_mut();
		// No desk is spare when one could not be made, or until the owner
		// has made one for the place last given up.
		let made = || {
			let desk = spare.pop()?;
			let source = source.clone();
			Some(Process { source, desk })
		};
		let placed = table.place(|held| held.source == source, made);
		let actor = placed.map(|(_, held)| held.desk.actor.clone());
		// A new place took a desk, and one given up for it took its own.
		let short = spare.len() < Self::ready(&table);
		drop((spare, table));
		if let Some(permit) = self.stocking.permit().filter(|_| short) {
			let this = self.this.clone();
			permit.run(&self.platform, async move {
				if let Some(owner) = this.upgrade() {
					owner.rest();
				}
			});
		}
		actor
	}
	/// How many desks to keep ready: one for each place left, and one for
	/// the access that takes a place nothing attached at.
	fn ready(table: &Table<P>) -> usize {
		table.vacancies() + 1
	}
	/// Stop hosting. Everything is withdrawn, each follower is told, and
	/// each answer owed is refused.
	pub(super) fn close(&self) {
		self.closed.set(true);
		drop(self.expiry.borrow_mut().take());
		drop(self.reviewing.borrow_mut().take());
		self.spare.borrow_mut().clear();
		self.fronts.borrow_mut().clear();
		self.applying.cancel();
		self.stocking.cancel();
		let asked = std::mem::take(&mut *self.asked.borrow_mut());
		asked.into_iter().for_each(|job| self.turn_away(job));
		let mut out = Out::<P>::default();
		self.table.borrow_mut().close(&mut out);
		self.apply(out);
	}
	fn turn_away(&self, job: Job) {
		if let Some(mut answer) = job.answer() {
			self.answer(&mut answer, Err(Refusal::Closed.into()));
		}
	}

	/// Whether a turn may queue one more request for `asker`. A desk with
	/// no place is refused as applying its request would refuse it.
	fn room(&self, asker: &Asker<Connection<'_>>) -> Result<(), Refusal> {
		if self.closed.get() {
			return Err(Refusal::Closed);
		}
		if let Asker::Desk(desk) = *asker {
			// Desk ids only rise and a place given up or gone never returns,
			// so a desk with no place now never has one again.
			let table = self.table.borrow();
			table.which(|held| held.desk.id == desk).ok_or(Refusal::Process)?;
		}
		job::room(self.asked.borrow().iter().map(Job::asker), asker)
	}
	/// Where this turn's answer goes once the owner has it. Every request
	/// is answered, so one sent without waiting for an answer is refused.
	fn answering(&self) -> Result<Resolver, String> {
		let deferred = self.host.defer_turn_if_answer().map_err(|error| error.to_string())?;
		deferred.ok_or_else(|| "a session answers what is asked of a live object".into())
	}
	/// Queue a job, and start applying the queue unless that already runs.
	/// A turn checks `room` for its asker first, so each asker has at most
	/// `MAX_ASKED` jobs queued. Readers together have at most
	/// `MAX_READERS_ASKED`, desks together `MAX_DESKS_ASKED`, and lifetimes
	/// together `MAX_LIFETIMES_ASKED`. A place given up or gone leaves what
	/// it queued to be refused when it is applied, and those jobs count
	/// against the desks' total until then. A request reaches a turn only if
	/// it fits the Host's ingress chunk, `QueueLimits.max_chunk_bytes` in
	/// `src/actors/vat/ingress.zig`, whatever transport it came over, so the
	/// desks' jobs carry at most `MAX_DESKS_ASKED` times it.
	///
	/// What the owner queues for itself counts against no asker, and is at
	/// most
	/// `(hosting::MAX_FOLLOWS + MAX_READERS_ASKED) * (MAX_IN_FLIGHT + 1) + MAX_PROCESSES + MAX_DESKS_ASKED + 1`.
	/// Every one of these jobs still queued was queued after the oldest of
	/// them, so a follower it names held a place then or was admitted by one
	/// of the at most `MAX_READERS_ASKED` follows queued ahead of it. Each
	/// follower queues a settle for each of its `MAX_IN_FLIGHT` sends the
	/// table has not yet settled, and one unfollow when its connection ends.
	/// A `Gone` is queued when an attached process's connection ends. At
	/// most `MAX_PROCESSES` places stand until their `Gone` is applied, and
	/// each attach applied after that end queues one more, so at most
	/// `MAX_PROCESSES + MAX_DESKS_ASKED` wait. One `Review` waits at a time,
	/// because its one sweep waits for the answer. A job that
	/// arrives after the session stopped hosting is refused.
	fn push(&self, job: Job) {
		if self.closed.get() {
			return self.turn_away(job);
		}
		self.asked.borrow_mut().push_back(job);
		self.wake();
	}
	/// Start applying the queue unless that already runs.
	fn wake(&self) {
		if let Some(permit) = self.applying.permit() {
			permit.run(&self.platform, Self::drain(self.this.clone()));
		}
	}
	fn report(&self, scope: &str, error: &glowcap::Error) {
		if let Some(state) = self.state.upgrade() {
			state.writer.report(scope, error);
		}
	}
	fn answer(&self, answer: &mut Resolver, result: Result<Argument, String>) {
		if let Err(error) = deferred::settle(answer, result) {
			self.report("answer a live object's caller", &error);
		}
	}

	/// Apply the queue until it is empty, and what the table has due each
	/// time round, so nothing due waits for the queue to empty. A job stays
	/// queued while the accesses it turns on are read, so stopping then
	/// refuses it with the rest. The owner is not held across a read.
	async fn drain(this: Weak<Self>) {
		loop {
			let Some(owner) = this.upgrade() else {
				return;
			};
			owner.expire();
			if owner.asked.borrow().is_empty() {
				return owner.rest();
			}
			let reads = owner.to_read();
			let (host, platform) = (owner.host.clone(), owner.platform.clone());
			drop(owner);
			let mut found = Vec::with_capacity(reads.len());
			for (process, source) in reads {
				found.push((process, access::read(host.clone(), platform.clone(), source).await));
			}
			let Some(owner) = this.upgrade() else {
				return;
			};
			let Some(job) = owner.asked.borrow_mut().pop_front() else {
				return;
			};
			let mut out = Out::<P>::default();
			owner.run(job, found, &mut out);
			owner.apply(out);
		}
	}
	/// Keep a desk for each access that may yet host, watch the accesses
	/// that have a place, and wait for the table's next expiry. The
	/// owner does this with nothing left to apply, and after a turn gave an
	/// access a place.
	fn rest(&self) {
		if let Err(error) = self.stock() {
			self.report("make room for a process to host live objects", &error);
		}
		self.watch();
		self.arm();
	}
	/// Apply one job. `found` is what was read for it: the access of the
	/// process that opened what a reader's request reaches, when one did,
	/// and every place's for a review.
	fn run(&self, job: Job, mut found: Vec<Found>, out: &mut Out<P>) {
		let mut table = self.table.borrow_mut();
		let mut admit = |table: &mut Table<P>, reach: Reach, out: &mut Out<P>| match found.pop() {
			Some((_, found)) => Ok::<_, String>(table.admit(reach.object, found?, out)?),
			None => Ok(()),
		};
		match job {
			Job::Lifetime { lifetime, answer } => table.observe_lifetime(lifetime, answer, out),
			Job::Process {
				desk,
				from,
				verb,
				args,
				mut answer,
			} => {
				let result = self.process(&mut table, desk, from, verb, &args, out);
				self.answer(&mut answer, result);
			}
			Job::Follow {
				reach,
				depth,
				inbox,
				from,
				mut answer,
			} => {
				let followed = admit(&mut table, reach, out).and_then(|()| {
					let same = |held: &Inbox<P>| match (&held.over, &from) {
						(Some((over, _)), Some(from)) => over.same_connection(from),
						_ => false,
					};
					let follower = || {
						let to = inbox.clone();
						let answer = None;
						let left = move || Job::Unfollow {
							reach,
							inbox,
							from: None,
							answer,
						};
						let over = from.as_ref().map(|connection| {
							let ended = self.ended(connection.borrowed(), left);
							(connection.borrowed(), Rc::new(ended))
						});
						let taking = deferred::Waits::new(MAX_IN_FLIGHT.into());
						Inbox { to, taking, over }
					};
					let (_, kind) = table.follow(reach, depth, same, follower, out)?;
					Ok(Argument::String(kind.into()))
				});
				self.answer(&mut answer, followed);
			}
			Job::Call {
				reach,
				verb,
				body,
				mut answer,
				..
			} => match admit(&mut table, reach, out) {
				Ok(()) => match table.call(reach, verb, body, answer, self.platform.monotonic_millis()) {
					Ok(_) => self.hand(&mut table, reach.object, out),
					Err((why, mut answer)) => self.answer(&mut answer, Err(why.into())),
				},
				Err(why) => self.answer(&mut answer, Err(why)),
			},
			Job::Unfollow {
				reach, inbox, answer, ..
			} => {
				let went = table.unfollow(reach, |held| held.to == inbox);
				if let Some(mut answer) = answer {
					self.answer(&mut answer, Ok(Argument::Boolean(went)));
				}
			}
			Job::Settled {
				object,
				follower,
				taken: Taken::Yes,
			} => table.settled(object, follower, out),
			// A reader that could not be reached cannot be told its follow ended.
			Job::Settled {
				object,
				follower,
				taken: Taken::Unreached,
			} => drop(table.let_go(object, follower)),
			Job::Settled {
				object,
				follower,
				taken: Taken::Late,
			} => {
				let inbox = table.let_go(object, follower);
				out.dropped.extend(inbox.map(|inbox| (inbox, Refusal::Slow)));
			}
			Job::Gone { desk } => {
				if let Some((process, _)) = table.which(|held| held.desk.id == desk) {
					table.gone(process, self.platform.monotonic_millis(), out);
					self.fronts.borrow_mut().prune(&table);
				}
			}
			Job::Review { answer } => {
				let mut failed = None;
				for (process, found) in found {
					match found {
						Ok(found) => table.found(process, found, out),
						Err(error) => failed = failed.or(Some(error)),
					}
				}
				self.fronts.borrow_mut().prune(&table);
				// tolerant: a session that stopped watching waits for no answer.
				let _stopped = answer.send(failed.map_or(Ok(()), Err));
			}
		}
	}

	/// What was asked at a desk, applied to the table for the process there.
	fn process(
		&self,
		table: &mut Table<P>,
		desk: u64,
		from: Option<Session>,
		verb: &'static str,
		args: &[Argument],
		out: &mut Out<P>,
	) -> Result<Argument, String> {
		let now = self.platform.monotonic_millis();
		let asked = FromProcess::read(Some(verb), args)?;
		let (process, _) = table.which(|held| held.desk.id == desk).ok_or(Refusal::Process)?;
		let is = |attached: &Asking<P>| attached.is(from.as_ref());
		if let FromProcess::Attach { inbox } = asked {
			table.attach(process, is, || {
				self.asking(desk, inbox.clone(), from.as_ref().map(Session::borrowed))
			})?;
		} else {
			table.asks(process, is)?;
		}
		match asked {
			FromProcess::Attach { .. } => self.fronts.borrow_mut().prune(table),
			FromProcess::Open { kind, state, under } => {
				let object = table
					.open(process, kind, state, under, now, out)
					.map_err(job::admission_line)?;
				return Ok(wire::opened(object));
			}
			FromProcess::Change { object, change } => {
				table.change(process, object, change, now, out)?;
				if !table.is_open(object) {
					self.fronts.borrow_mut().prune(table);
				}
			}
			FromProcess::Withdraw { object } => {
				table.withdraw(process, object, out)?;
				self.fronts.borrow_mut().prune(table);
			}
			FromProcess::Link { object, held, target } => table.link(process, object, held, target)?,
			FromProcess::Share { object, shown, named } => {
				let entropy = named.map(named_entropy);
				let linked = table.share(
					process,
					object,
					shown,
					entropy,
					|reach| {
						let at = Rc::new(Cell::new(reach));
						let serving = at.clone();
						let reader = || {
							let read = move || serving.get();
							Box::new(actors::reader(self.this.clone(), read)) as glowcap::Behavior
						};
						let name = match entropy {
							Some(entropy) => self.host.publish_durable_with_entropy(entropy, reader)?,
							None => self.host.publish_durable(reader)?,
						};
						Ok::<_, glowcap::Error>(Published { name, at })
					},
					|reach, published| published.at.set(reach),
					out,
				)?;
				let share = linked.map_err(|error| error.to_string())?;
				let name = table.link_of(share).ok_or(Refusal::Share)?.name.clone();
				return Ok(wire::shared(share, name));
			}
			FromProcess::ShareLifetime { share, inbox } => {
				let handed = table.share_lifetime(
					process,
					share,
					|lifetime| {
						let actor = self.host.spawn(actors::lifetime(self.this.clone(), lifetime))?;
						self.host
							.tell(inbox, wire::TAKE_LIFETIME, &[Argument::Reference(actor)])
					},
					out,
				)?;
				handed.map_err(|error| error.to_string())?;
			}
			FromProcess::Unshare { share } => table.unshare(process, share, out)?,
			FromProcess::RegisterDirectContinuation { object, turn } => {
				self.register_direct(table, process, object, *turn)?
			}
			FromProcess::RetireDirectContinuation { object, turn } => {
				self.fronts.borrow_mut().retire(process, object, *turn)?
			}
			FromProcess::Settle { call, outcome } => {
				let mut answer = table.settle(process, call, outcome)?;
				// The process's line is the cause. The code says who refused.
				let outcome = outcome
					.map(wire::outcome)
					.map_err(|line| FailureCode::LiveControlRefused.line(line));
				deferred::settle(&mut answer, outcome).map_err(|error| error.to_string())?;
			}
		}
		Ok(Argument::Void)
	}
	/// The one that attaches at a desk over `from`, with the wait for that
	/// connection to end.
	fn asking(&self, desk: u64, inbox: Ref, from: Option<Session>) -> Asking<P> {
		let over = from.map(|connection| {
			let ended = self.ended(connection.borrowed(), move || Job::Gone { desk });
			(connection, ended)
		});
		Asking { inbox, over }
	}
	/// Queue `job` when `connection` ends.
	fn ended(&self, connection: Session, job: impl FnOnce() -> Job + 'static) -> P::Task {
		let this = self.this.clone();
		self.platform.spawn(async move {
			// tolerant: however it ended, nothing is there to take a send or
			// a call.
			let _how = connection.ended().await;
			if let Some(owner) = this.upgrade() {
				owner.push(job());
			}
		})
	}
	/// Send the process that opened an object each call that waits for it.
	fn hand(&self, table: &mut Table<P>, object: ObjectId, out: &mut Out<P>) {
		let Some((process, _)) = table.opener(object) else {
			return;
		};
		let Some(inbox) = table.attached(process).map(|attached| attached.inbox.clone()) else {
			return;
		};
		let Ok(calls) = table.calls(process, hosting::MAX_CALLS) else {
			return;
		};
		for call in calls {
			if let Err(error) = self.host.tell(&inbox, wire::CALL, &wire::call(&call)) {
				self.report("send a call to the process that answers it", &error);
				table.unsent(process, call.id, out);
			}
		}
	}
}
