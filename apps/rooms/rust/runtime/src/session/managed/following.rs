//! The live objects a session follows for its views.
//!
//! A view asks for the object a line's link names and holds a follow of
//! it. The application's table says what the session follows, within what
//! bounds, and what each stop means. This owner tells the table what
//! happened and does what it answers: it reaches a link's host, makes the
//! inbox that host sends to, asks to follow, and watches the connection the
//! follow came over. The table holds every handle, and this module keeps no
//! second record of one.
//!
//! A host waits for each send to be taken. An inbox's turn hands the send
//! to the table and answers in that turn, so the session queues nothing a
//! host sent. A session whose views want nothing runs no task. An inbox
//! lasts until its host lets it go or their connection ends.
//!
//! A view on a page reaches its session by reference, and `asked` is the
//! actor that holds a follow for one. An actor cannot be made inside the
//! turn that asks, so this owner keeps one ready for each view the session
//! has room for.
use super::{State, deferred, supervision::retirement::exporter};
use glowcap::{Argument, BreakCause, BreakOrigin, BreakReason, ErrorKind, Host, Ref, loam};
use rooms_application::{
	failure::Failure,
	live::{
		Held,
		following::{
			self, Ask, Attempt, ChildStamp, ControlStamp, Effects, Failed, FollowId, Following, Refusal, Via, View,
			Wanted,
		},
		hosting::{Call, MAX_CALLS},
	},
	room::authority::REQUEST_TIMEOUT_MS,
	word::Word,
};
use rooms_glowcap::{
	client::{Deadline, Tasks},
	live::{self as wire, FromReader},
};
use std::{
	cell::RefCell,
	future::IntoFuture,
	marker::PhantomData,
	rc::{Rc, Weak},
};
use tokio::sync::watch;

pub(super) mod asked;

/// The longest the session waits on a control's host for a view. It ends as
/// far inside the time the view waits for its answer as a read does.
const CALL_WAIT_MS: u64 = REQUEST_TIMEOUT_MS - deferred::LONG_POLL_MS;

/// What the table reaches its follows by in this session.
struct Handles<P>(PhantomData<P>);
impl<P: Tasks + 'static> following::Handles for Handles<P> {
	type Reference = Ref;
	type Asking = P::Task;
	type Reached = Reached;
	type Wake = Rc<watch::Sender<()>>;
}
/// Where the session asked to follow, and where that host sends.
struct Reached {
	share: Ref,
	inbox: Ref,
}
type Table<P> = Following<Handles<P>>;
type Out<P> = Effects<Handles<P>>;

pub(super) struct Owner<P: Tasks + Deadline + Clone + 'static> {
	this: Weak<Self>,
	host: Host,
	platform: P,
	state: Weak<State<P>>,
	table: RefCell<Table<P>>,
	/// The actors no view was answered.
	spare: RefCell<Vec<asked::Spare<P>>>,
	/// The holds views let go, until the task below ends each.
	left: RefCell<Vec<asked::Held<P>>>,
	/// The one task that ends the holds views let go and makes an actor
	/// for each place they gave up.
	resting: Rc<deferred::Waits<P>>,
	/// The calls of controls whose outcomes views wait for. The session
	/// waits on as many as one process holds unsettled.
	calling: Rc<deferred::Waits<P>>,
}

/// One view's hold on a live object its session follows. Dropping it lets
/// the object go once no other view holds it. An actor the host owns holds
/// it, so it reaches its owner only while the session has one.
pub(super) struct Follow<P: Tasks + Deadline + Clone + 'static> {
	owner: Weak<Owner<P>>,
	id: FollowId,
	/// Says when the object is worth reading again. However many changes
	/// arrived meanwhile, the view reads once. It closes when the session
	/// lets the object go, which it does under a view only as it closes.
	changed: watch::Receiver<()>,
}
impl<P: Tasks + Deadline + Clone + 'static> Follow<P> {
	/// The object as the session holds it now.
	fn read(&self) -> Result<View, Refusal> {
		let owner = self.owner.upgrade().ok_or(Refusal::Follow)?;
		owner.table.borrow().view(self.id)
	}
}
impl<P: Tasks + Deadline + Clone + 'static> Drop for Follow<P> {
	fn drop(&mut self) {
		let Some(owner) = self.owner.upgrade() else {
			return;
		};
		let mut out = Out::<P>::default();
		owner.table.borrow_mut().release(self.id, &mut out);
		owner.apply(out);
	}
}

impl<P: Tasks + Deadline + Clone + 'static> Owner<P> {
	/// Start following. This runs outside any turn, where the host spawns.
	pub(super) fn start(state: &Rc<State<P>>) -> glowcap::Result<Rc<Self>> {
		let owner = Rc::new_cyclic(|this| Self {
			this: this.clone(),
			host: state.writer.host.clone(),
			platform: state.platform.clone(),
			state: Rc::downgrade(state),
			table: RefCell::new(Following::new(rooms_application::agents::kinds().collect())),
			spare: RefCell::new(Vec::new()),
			left: RefCell::new(Vec::new()),
			resting: deferred::Waits::new(1),
			calling: deferred::Waits::new(MAX_CALLS),
		});
		owner.stock()?;
		Ok(owner)
	}
	/// Keep an actor ready for each view the session has room for, while it
	/// is open.
	fn stock(&self) -> glowcap::Result<()> {
		if self.state.upgrade().is_none_or(|state| state.closing.get()) {
			return Ok(());
		}
		let ready = self.table.borrow().vacancies();
		let mut spare = self.spare.borrow_mut();
		while spare.len() < ready {
			spare.push(asked::Spare::make(&self.host)?);
		}
		Ok(())
	}
	/// End a hold its view let go. A view may go in a turn, where the host
	/// neither answers nor spawns, so one task ends each hold and then
	/// stocks: a view takes its actor with it, and the session is short of
	/// one for the place the view gave up.
	fn leave(&self, held: asked::Held<P>) {
		self.left.borrow_mut().push(held);
		let Some(permit) = self.resting.permit() else {
			return;
		};
		let this = self.this.clone();
		permit.run(&self.platform, async move {
			let Some(owner) = this.upgrade() else {
				return;
			};
			// Nothing from here to the end awaits, so a leave that finds this
			// task's permit taken pushed its hold before this take. An await
			// after the take would leave a hold pushed during it unended until
			// the next leave.
			let left = std::mem::take(&mut *owner.left.borrow_mut());
			for held in left {
				if let Err(error) = held.end() {
					owner.report("refuse a view of a followed live object", &error);
				}
			}
			if let Err(error) = owner.stock() {
				owner.report("make room for a view to follow a live object", &error);
			}
		});
	}
	/// Hold the object a view wants. The table says whether that asks its
	/// host, and the work that asks starts here.
	fn follow(&self, wanted: Wanted, parent: Option<ChildStamp>) -> Result<Follow<P>, Refusal> {
		let ask = |id, asked| self.platform.spawn(Self::ask(self.this.clone(), id, asked));
		let mut out = Out::<P>::default();
		let wanted = match parent {
			Some(parent) => self.table.borrow_mut().want_child(wanted, parent, ask, &mut out),
			None => self.table.borrow_mut().want(wanted, ask, &mut out),
		};
		self.apply(out);
		let (id, wake) = wanted?;
		Ok(Follow {
			owner: self.this.clone(),
			id,
			changed: wake.subscribe(),
		})
	}
	/// Call the control a followed object's copy names by `control`, for a
	/// view. The call goes to its host as written, and the view's answer
	/// is the outcome that host gives within `CALL_WAIT_MS`. Every refusal
	/// made in this turn is made before anything is sent.
	fn call(
		&self,
		id: FollowId,
		stamp: ControlStamp,
		control: Held,
		verb: Word,
		body: &[u8],
	) -> Result<Argument, String> {
		Call::fits(body.len()).map_err(|refused| refused.to_string())?;
		let reference = self.table.borrow().control(id, stamp, control)?.clone();
		let permit = self.calling.permit().ok_or(Refusal::Calls)?;
		let deferred = self.host.defer_turn_if_answer().map_err(|error| error.to_string())?;
		let mut answer = deferred.ok_or("a control answers what a view calls")?;
		let (verb, args) = FromReader::Call { verb, body }.write();
		let asked = self.host.send(&reference, verb, &args);
		let (this, platform) = (self.this.clone(), self.platform.clone());
		permit.run(&self.platform, async move {
			let outcome = match platform.within(CALL_WAIT_MS, asked.into_future()).await {
				Some(Ok(answer)) => outcome(answer),
				Some(Err(error)) => Err(deferred::line(&error)),
				None => Err("the control's host did not answer in time".into()),
			};
			if let Err(error) = deferred::settle(&mut answer, outcome)
				&& let Some(owner) = this.upgrade()
			{
				owner.report("answer a view that called a control", &error);
			}
		});
		Ok(Argument::Void)
	}
	/// Let everything go: the session is closing.
	pub(super) fn close(&self) {
		self.spare.borrow_mut().clear();
		self.calling.cancel();
		let mut out = Out::<P>::default();
		self.table.borrow_mut().close(&mut out);
		self.apply(out);
	}

	/// Reach the object's host, ask to follow, and wait for the connection
	/// the follow came over to end. An object under another is reached by
	/// the reference that one's copy holds, and a linked one by its link. The table holds this work and drops it when
	/// the follow stops or goes, so it runs no further than its next wait.
	/// The view is told which of the ways a reader tells apart an ask
	/// failed (`ungranted`). Every failure is reported but two: an ask to
	/// repeat, which committed nothing, and a host's refusal in a line this
	/// session has a code for.
	async fn ask(this: Weak<Self>, attempt: Attempt, ask: Ask<Ref>) {
		let Some((host, platform)) = this.upgrade().map(|owner| (owner.host.clone(), owner.platform.clone())) else {
			return;
		};
		let change = |change: &dyn Fn(&mut Table<P>, &mut Out<P>)| {
			if let Some(owner) = this.upgrade() {
				let mut out = Out::<P>::default();
				change(&mut owner.table.borrow_mut(), &mut out);
				owner.apply(out);
			}
		};
		let failed = |how: Failed<'_>| change(&|table, out| table.failed(attempt, how, out));
		let report = |scope: &str, error: &glowcap::Error| {
			if let Some(owner) = this.upgrade() {
				owner.report(scope, error);
			}
		};
		let silent = || loam::refusal("the host did not answer in time");

		let share = match ask.via {
			Via::Reference(share) => share,
			Via::Link(link) => match platform.within(REQUEST_TIMEOUT_MS, host.enliven(&link)).await {
				Some(Ok(share)) => share,
				Some(Err(error)) if error.is_publication_not_found() => return failed(Failed::Nothing),
				Some(Err(error)) => {
					let how = unasked(&error);
					if how != Failed::Opening {
						report("reach a followed live object's host", &error);
					}
					return failed(how);
				}
				None => {
					report("reach a followed live object's host", &silent());
					return failed(Failed::Unreached);
				}
			},
		};
		let made = host.spawn(inbox(this.clone(), attempt));
		let (connection, inbox) = match made.and_then(|inbox| Ok((exporter(&host, &share)?, inbox))) {
			Ok(made) => made,
			Err(error) => {
				report("make a followed live object's inbox", &error);
				return failed(Failed::Unreached);
			}
		};
		let reached = Reached {
			share: share.clone(),
			inbox: inbox.clone(),
		};
		let held = this
			.upgrade()
			.map(|owner| owner.table.borrow_mut().reached(attempt, reached));
		if !matches!(held, Some(Ok(()))) {
			return;
		}
		let (verb, args) = FromReader::Follow {
			depth: ask.depth,
			inbox: &inbox,
		}
		.write();
		let asked = host.send(&share, verb, &args);
		drop((share, inbox, args));

		let ended = async {
			match connection {
				// tolerant: however it ended, its host sends no more.
				Some(connection) => drop(connection.ended().await),
				// The link names an object this session hosts itself.
				None => std::future::pending().await,
			}
		};
		tokio::pin!(ended);
		let answer = tokio::select! {
			answer = platform.within(REQUEST_TIMEOUT_MS, asked.into_future()) => answer,
			() = &mut ended => return failed(Failed::Lost),
		};
		match &answer {
			Some(Ok(kind)) => change(&|table, out| table.answered(attempt, kind.as_str(), out)),
			Some(Err(error)) => {
				let how = unasked(error);
				let coded = error.application_message().and_then(Failure::parse).is_some();
				if how != Failed::Opening && !coded {
					report("follow a live object", error);
				}
				return failed(how);
			}
			None => {
				report("follow a live object", &silent());
				return failed(Failed::Unanswered);
			}
		}
		ended.await;
		failed(Failed::Lost);
	}
	fn report(&self, scope: &str, error: &glowcap::Error) {
		if let Some(state) = self.state.upgrade() {
			state.writer.report(scope, error);
		}
	}

	/// Do what the table answered: wake the views of each object that
	/// changed, report each copy a host's sends retired, and let go what
	/// the session held for each follow that stopped or went.
	fn apply(&self, out: Out<P>) {
		for wake in out.woke {
			wake.send_replace(());
		}
		for retired in out.retired {
			self.report(
				"retire a followed live object's copy",
				&loam::refusal(retired.to_string()),
			);
		}
		for left in out.left {
			let Some(reached) = left.reached.filter(|_| left.unfollow) else {
				continue;
			};
			let (verb, args) = FromReader::Unfollow { inbox: &reached.inbox }.write();
			// The answer says only whether a follower went, so nothing waits
			// for it. A host this never reaches lets the follower go when
			// the connection ends.
			if let Err(error) = self.host.send(&reached.share, verb, &args).into_admitted() {
				self.report("let go of a followed live object", &error);
			}
		}
	}
}

/// How an ask its host did not grant failed, as far as a reader is told the
/// ways apart, by the binding's kind and cause and the line the application
/// gave. A host that answered has refused, in its own line when it gave one.
/// A would-block committed nothing and clears with time, as a connection
/// still opening does, so the view asks again. An address on a transport
/// this session does not dial was never asked. Every other cause is a host
/// this session did not reach.
fn ungranted(kind: ErrorKind, cause: BreakCause, line: Option<&str>) -> Failed<'_> {
	match (cause.origin, cause.reason) {
		_ if line.is_some() => Failed::Refused(line),
		_ if kind == ErrorKind::Other(loam::WOULD_BLOCK) => Failed::Opening,
		(BreakOrigin::Partner, _) => Failed::Refused(None),
		(BreakOrigin::Local, BreakReason::TransportUnavailable) => Failed::Undialed,
		_ => Failed::Unreached,
	}
}
/// How the ask that ended in `error` failed.
fn unasked(error: &glowcap::Error) -> Failed<'_> {
	ungranted(error.kind(), error.cause(), error.application_message())
}

/// The outcome a control's host answered, held to what a call's answer may
/// be before the view is given it.
fn outcome(answer: Argument) -> Result<Argument, String> {
	let bytes = wire::read_outcome(answer).map_err(|invalid| invalid.to_string())?;
	Call::fits(bytes.len()).map_err(|refused| refused.to_string())?;
	Ok(wire::outcome(&bytes))
}

/// Where a host sends what a follow is owed. A turn hands the table what
/// arrived and answers with what the table says.
fn inbox<P: Tasks + Deadline + Clone + 'static>(
	owner: Weak<Owner<P>>,
	attempt: Attempt,
) -> impl FnMut(Option<&str>, &[Argument]) -> Result<Argument, String> {
	move |verb, args| {
		let owner = owner.upgrade().ok_or(Refusal::Follow)?;
		let mut out = Out::<P>::default();
		let taken = owner.table.borrow_mut().told(attempt, wire::told(verb, args), &mut out);
		owner.apply(out);
		taken?;
		Ok(Argument::Void)
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn an_ask_its_host_did_not_grant_is_told_apart_by_the_bindings_kind_and_cause() {
		// A would-block committed nothing. The view asks again, and is never
		// told that its host cannot be reached.
		let blocked = ErrorKind::Other(loam::WOULD_BLOCK);
		assert_eq!(ungranted(blocked, BreakCause::default(), None), Failed::Opening);
		// A host that answered has refused, in its line when it gave one.
		let line = Some("this session is hosting as much as it can");
		assert_eq!(
			ungranted(ErrorKind::Broken, BreakCause::partner(), line),
			Failed::Refused(line)
		);
		let unsaid = BreakCause {
			reason: BreakReason::Refused,
			..BreakCause::partner()
		};
		assert_eq!(ungranted(ErrorKind::Broken, unsaid, None), Failed::Refused(None));
		// An address on a transport this session does not dial was never asked.
		let undialed = glowcap::Error::transport_unavailable("no provider");
		assert_eq!(unasked(&undialed), Failed::Undialed);
		// Every other cause is a host that was not reached.
		for (kind, cause) in [
			(ErrorKind::Io, BreakCause::default()),
			(ErrorKind::TimedOut, BreakCause::default()),
			(ErrorKind::Closed, BreakCause::local(BreakReason::Closed)),
			(ErrorKind::Broken, BreakCause::local(BreakReason::PeerUnreachable)),
		] {
			assert_eq!(ungranted(kind, cause, None), Failed::Unreached, "{kind:?}");
		}
	}
}
