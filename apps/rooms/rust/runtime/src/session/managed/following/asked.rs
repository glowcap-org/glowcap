//! A view's follow, asked through a reference.
//!
//! A view on a page reaches its session by reference, so the session
//! answers each follow a view asks for with an actor that holds it. The
//! owner makes each actor ahead of the view that asks through it. A read
//! answers when the object is worth reading again: at once the first time,
//! and then when the object changed or its follow stopped. A read that
//! waits `LONG_POLL_MS` for neither answers nothing, and the view reads
//! again.
//!
//! A hold lasts while it is read. One that is asked nothing for as long as
//! a request may take is let go, which is how a view leaves whose
//! connection ended, whose access was paused or revoked, or that forgot
//! what it held. The actor runs one wait at a time: for a change while a
//! read is owed its answer, and for the next read otherwise. An actor
//! whose hold was let go answers no view again, since the view that asked
//! may still hold its reference.
use super::{
	super::{State, deferred},
	Follow,
};
use glowcap::{Argument, Host, Ref, Resolver, loam};
use rooms_application::{
	live::{
		self,
		following::{ChildStamp, ControlStamp, Refusal, Wanted},
	},
	room::authority::REQUEST_TIMEOUT_MS,
	word::Word,
};
use rooms_glowcap::{
	client::{Deadline, Tasks},
	live::{self as wire, FromView},
};
use std::{
	cell::RefCell,
	rc::{Rc, Weak},
};
use tokio::sync::watch;

/// An actor no view has asked through.
pub(super) struct Spare<P: Tasks + Deadline + Clone + 'static> {
	actor: Ref,
	asked: Rc<Asked<P>>,
}
struct Asked<P: Tasks + Deadline + Clone + 'static> {
	/// The hold, from the turn a view asked until it was let go.
	held: RefCell<Option<Held<P>>>,
}
pub(super) struct Held<P: Tasks + Deadline + Clone + 'static> {
	follow: Follow<P>,
	/// The answer a read waits for. A view reads once at a time.
	owed: Option<Resolver>,
	/// The one wait this hold runs. Replacing it ends the one before.
	wait: P::Task,
}

impl<P: Tasks + Deadline + Clone + 'static> Spare<P> {
	/// This runs outside any turn, where the host spawns.
	pub(super) fn make(host: &Host) -> glowcap::Result<Self> {
		let asked = Rc::new(Asked {
			held: RefCell::new(None),
		});
		let turns = asked.clone();
		let actor = host.spawn(move |verb, args| match FromView::read(verb, args)? {
			FromView::Read => turns.read(),
			FromView::Release => {
				turns.let_go();
				Ok(Argument::Void)
			}
			FromView::Call {
				stamp,
				control,
				verb,
				body,
			} => turns.call(stamp, control, verb, body),
		})?;
		Ok(Self { actor, asked })
	}
}

/// Answer a view a hold on the object it wants. One of the actors kept
/// ready holds the follow, and `disclose` makes of it the reference the
/// view is answered. This runs in the asking turn. A view that was answered
/// nothing holds nothing, and its actor stays ready.
pub(in crate::session::managed) fn open<P: Tasks + Deadline + Clone + 'static>(
	state: &Rc<State<P>>,
	wanted: Wanted,
	parent: Option<ChildStamp>,
	disclose: impl FnOnce(&Ref) -> glowcap::Result<Argument>,
) -> glowcap::Result<Argument> {
	if state.closing.get() {
		return Err(loam::refusal("session is closing"));
	}
	let owner = state.following.borrow().clone();
	let owner = owner.ok_or_else(|| loam::refusal("session live following is not initialized"))?;
	let refused = |refusal: Refusal| loam::refusal(refusal.to_string());
	// None is ready while the owner makes one for a place just given up.
	let spare = owner.spare.borrow_mut().pop();
	let spare = spare.ok_or_else(|| refused(Refusal::Full))?;
	let held = owner.follow(wanted, parent);
	let held = held.map(|follow| spare.asked.hold(&owner.platform, follow));
	let disclosed = held.map_err(refused).and_then(|()| disclose(&spare.actor));
	if disclosed.is_err() {
		// No read is owed, so the hold ends here.
		let unheld = spare.asked.held.borrow_mut().take();
		drop(unheld);
		owner.spare.borrow_mut().push(spare);
	}
	disclosed
}

impl<P: Tasks + Deadline + Clone + 'static> Held<P> {
	/// Refuse the read this hold owes, end its wait, and let its follow
	/// go. This runs outside any turn, where the host answers.
	pub(super) fn end(mut self) -> glowcap::Result<()> {
		match self.owed.take() {
			Some(mut answer) => deferred::settle(&mut answer, Err(Refusal::Follow.into())),
			None => Ok(()),
		}
	}
}

impl<P: Tasks + Deadline + Clone + 'static> Asked<P> {
	fn hold(self: &Rc<Self>, platform: &P, mut follow: Follow<P>) {
		// The first read answers at once.
		follow.changed.mark_changed();
		let wait = Self::lapse(Rc::downgrade(self), follow.changed.clone(), platform.clone());
		let wait = platform.spawn(wait);
		let owed = None;
		*self.held.borrow_mut() = Some(Held { follow, owed, wait });
	}
	/// A turn that reads. Its answer is owed until the object changes or
	/// the read has waited long enough.
	fn read(self: &Rc<Self>) -> Result<Argument, String> {
		let mut held = self.held.borrow_mut();
		let held = held.as_mut().ok_or(Refusal::Follow)?;
		if held.owed.is_some() {
			return Err("a view reads a followed live object once at a time".into());
		}
		let owner = held.follow.owner.upgrade().ok_or(Refusal::Follow)?;
		let deferred = owner.host.defer_turn_if_answer();
		let answer = deferred.map_err(|error| error.to_string())?;
		let answer = answer.ok_or("a followed live object answers what a view reads")?;
		let platform = owner.platform.clone();
		let answering = Self::answer(Rc::downgrade(self), held.follow.changed.clone(), platform.clone());
		held.owed = Some(answer);
		held.wait = platform.spawn(answering);
		Ok(Argument::Void)
	}
	/// A turn that calls a control the object's copy names. Its answer is
	/// the outcome the control's host gives, whatever the view reads
	/// meanwhile.
	fn call(&self, stamp: ControlStamp, control: live::Held, verb: Word, body: &[u8]) -> Result<Argument, String> {
		let held = self.held.borrow();
		let held = held.as_ref().ok_or(Refusal::Follow)?;
		let owner = held.follow.owner.upgrade().ok_or(Refusal::Follow)?;
		owner.call(held.follow.id, stamp, control, verb, body)
	}
	/// Answer the read that is owed, then wait for the next.
	async fn answer(this: Weak<Self>, mut changed: watch::Receiver<()>, platform: P) {
		let moved = platform.within(deferred::LONG_POLL_MS, changed.changed()).await;
		let Some(asked) = this.upgrade() else {
			return;
		};
		let view = match moved {
			None => Ok(Argument::Void),
			Some(Ok(())) => asked.view(&changed),
			// The session let the follow go, as it does when it closes.
			Some(Err(_)) => Err(Refusal::Follow.into()),
		};
		let over = view.is_err();
		asked.settle(view);
		if over {
			return asked.let_go();
		}
		drop(asked);
		Self::lapse(this, changed, platform).await;
	}
	/// Wait for the next read, and let the hold go when none came in the
	/// time a request may take. A read replaces this wait. It ends at once
	/// when the session lets the follow go.
	async fn lapse(this: Weak<Self>, mut changed: watch::Receiver<()>, platform: P) {
		let gone = async { while changed.changed().await.is_ok() {} };
		platform.within(REQUEST_TIMEOUT_MS, gone).await;
		if let Some(asked) = this.upgrade() {
			asked.let_go();
		}
	}
	/// The object as the session holds it now, for a view that has seen
	/// every change before `seen`.
	fn view(&self, seen: &watch::Receiver<()>) -> Result<Argument, String> {
		let mut held = self.held.borrow_mut();
		let held = held.as_mut().ok_or(Refusal::Follow)?;
		held.follow.changed = seen.clone();
		Ok(wire::view(held.follow.read()?))
	}
	/// Settle the read that is owed, if one is. This runs in the wait that
	/// answers, outside any turn.
	fn settle(&self, result: Result<Argument, String>) {
		let mut held = self.held.borrow_mut();
		let Some(held) = held.as_mut() else {
			return;
		};
		if let Some(mut answer) = held.owed.take()
			&& let Err(error) = deferred::settle(&mut answer, result)
			&& let Some(owner) = held.follow.owner.upgrade()
		{
			owner.report("answer a view of a followed live object", &error);
		}
	}
	/// Let the hold go. From here the actor answers nothing, and the owner
	/// ends the hold: a read it owes is refused, its wait ends, and the
	/// session follows on only for its other views.
	fn let_go(&self) {
		let held = self.held.borrow_mut().take();
		if let Some(held) = held
			&& let Some(owner) = held.follow.owner.upgrade()
		{
			owner.leave(held);
		}
	}
}

impl<P: Tasks + Deadline + Clone + 'static> Drop for Asked<P> {
	fn drop(&mut self) {
		// A disconnected page can lose its last reference without a Release.
		// The Host frees this actor inside a callback. Use the ordinary leave
		// task so Unfollow and replenishing the spare actor run after it returns.
		self.let_go();
	}
}
