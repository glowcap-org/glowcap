//! A process hosts live objects in the session it holds an access to, and
//! a view follows the objects its lines link.
use super::*;
use crate::live::{self, FromProcess, FromView};
use rooms_application::live::{
	Held, Live, Share,
	following::{ChildStamp, ControlStamp, Stopped, View, Wanted},
	hosted,
	hosting::{CallId, ObjectId, ShareId},
};
use rooms_application::word::Word;

/// One process's hosting in a session.
pub struct Hosting<D> {
	caller: Caller<D>,
	reference: Ref,
}
impl<D: Deadline + Clone> Workspace<D> {
	/// Host live objects in this session under this access, which hosts one
	/// process. The session sends each call of a control to `inbox` as
	/// `live::CALL`. The hosting lasts as the access and this connection to
	/// the session do.
	pub async fn live_hosting(&self, inbox: &Ref) -> Result<Hosting<D>, Error> {
		let desk = self.live_desk().await?;
		self.live_hosting_at(desk, inbox).await
	}
	/// The desk where the process under this access attaches.
	pub async fn live_desk(&self) -> Result<Ref, Error> {
		self.reader(live::HOSTING, &[]).await
	}
	/// Attach at `desk`. The desk can be retired between the ask and the
	/// attach, and the client cannot see that from the refusal, so when the
	/// session refuses the attach it asks for the desk once more and attaches
	/// there. The second answer is final.
	pub async fn live_hosting_at(&self, desk: Ref, inbox: &Ref) -> Result<Hosting<D>, Error> {
		let attach = async |reference: Ref| {
			let hosting = Hosting {
				caller: self.caller.clone(),
				reference,
			};
			hosting.ask(&FromProcess::Attach { inbox }).await?;
			Ok(hosting)
		};
		let refused = match attach(desk).await {
			// A break the session sent with its reason is its refusal. A
			// lost connection or a missed deadline is not.
			Err(Error::Binding(cause)) if cause.application_message().is_some() => Error::Binding(cause),
			attached => return attached,
		};
		attach_once_more(refused, || self.live_desk(), attach).await
	}
}

/// After the session refused an attach, ask for the desk once more and
/// attach at what it answers. A refused attach commits nothing, so one at a
/// place that still stands is refused again and changes nothing.
async fn attach_once_more<R, T>(
	refused: Error,
	ask: impl AsyncFnOnce() -> Result<R, Error>,
	attach: impl AsyncFnOnce(R) -> Result<T, Error>,
) -> Result<T, Error> {
	match ask().await {
		Ok(desk) => attach(desk).await,
		// tolerant: the attach's refusal names why hosting failed, and a
		// second ask that fails names only the retry.
		Err(_) => Err(refused),
	}
}
impl<D: Deadline> Hosting<D> {
	async fn ask(&self, asked: &FromProcess<'_>) -> Result<Argument, Error> {
		let (verb, args) = asked.write();
		let unanswered = "the session did not answer its live host";
		self.caller.call(&self.reference, verb, &args, unanswered).await
	}
	/// Open an object from a whole state of its kind, alone or under a
	/// number an object this process opened names.
	pub async fn open<S: Live>(&self, state: &S, under: Option<(ObjectId, Held)>) -> Result<ObjectId, Error> {
		let state = &hosted::state(state).map_err(|refused| loam::refusal(refused.to_string()))?;
		let kind = S::KIND;
		let answer = self.ask(&FromProcess::Open { kind, state, under }).await?;
		live::read_opened(&answer).map_err(|invalid| loam::refusal(invalid.to_string()).into())
	}
	pub async fn change<S: Live>(&self, object: ObjectId, change: &S::Change) -> Result<(), Error> {
		let change = &hosted::change::<S>(change).map_err(|refused| loam::refusal(refused.to_string()))?;
		self.ask(&FromProcess::Change { object, change }).await.map(drop)
	}
	pub async fn withdraw(&self, object: ObjectId) -> Result<(), Error> {
		self.ask(&FromProcess::Withdraw { object }).await.map(drop)
	}
	/// Name `target` by a number `object` names, both opened by this
	/// process, so a share of `object` reaches `target` by it.
	pub async fn link(&self, object: ObjectId, held: Held, target: ObjectId) -> Result<(), Error> {
		self.ask(&FromProcess::Link { object, held, target }).await.map(drop)
	}
	/// Share an object. The answer is the share and the name its link is
	/// made of, beside the locator this process reached the session by. A
	/// share `named` by a secret keeps one link for it: a later share with
	/// the same name replaces it under that link.
	pub async fn share(
		&self,
		object: ObjectId,
		shown: Share,
		named: Option<&[u8; live::NAME_BYTES]>,
	) -> Result<(ShareId, String), Error> {
		let answer = self.ask(&FromProcess::Share { object, shown, named }).await?;
		let read = live::read_shared(&answer).map(|(share, name)| (share, name.to_owned()));
		read.map_err(|invalid| loam::refusal(invalid.to_string()).into())
	}
	/// Observe this share while its object can still serve the room. A new observation
	/// replaces the previous one, including a wait left behind by an earlier seat.
	pub async fn share_lifetime(&self, share: ShareId) -> Result<Ref, Error> {
		use std::{
			cell::RefCell,
			future::poll_fn,
			rc::Rc,
			task::{Poll, Waker},
		};
		// The desk hands the observation directly to this one-use inbox. A
		// publication can then wait for hours without reserving a managed
		// workspace operation for the duration of that wait.
		let received = Rc::new(RefCell::new((None::<Ref>, None::<Waker>)));
		let mut recipient = Some(Rc::downgrade(&received));
		let inbox = self.caller.host().spawn(move |verb, args| {
			let (Some(live::TAKE_LIFETIME), [Argument::Reference(reference)]) = (verb, args) else {
				return Err("a share lifetime inbox takes one observation".into());
			};
			let slot = recipient
				.take()
				.and_then(|slot| slot.upgrade())
				.ok_or("share lifetime inbox closed")?;
			let (held, waiting) = &mut *slot.borrow_mut();
			*held = Some(reference.clone());
			if let Some(waiting) = waiting.take() {
				waiting.wake();
			}
			Ok(Argument::Void)
		})?;
		if self.ask(&FromProcess::ShareLifetime { share, inbox: &inbox }).await? != Argument::Void {
			return Err(loam::refusal("invalid share lifetime acknowledgment").into());
		}
		let take = poll_fn(|context| {
			let (held, waiting) = &mut *received.borrow_mut();
			if let Some(reference) = held.take() {
				return Poll::Ready(reference);
			}
			*waiting = Some(context.waker().clone());
			Poll::Pending
		});
		self.caller
			.platform()
			.within(rooms_application::room::authority::REQUEST_TIMEOUT_MS, take)
			.await
			.ok_or(Error::Timeout("the session did not hand over the share lifetime"))
	}
	pub async fn unshare(&self, share: ShareId) -> Result<(), Error> {
		self.ask(&FromProcess::Unshare { share }).await.map(drop)
	}
	/// Arm one pending direct turn before offering its continuation to its peer.
	pub async fn register_direct_continuation(&self, object: ObjectId, turn: [u8; 32]) -> Result<(), Error> {
		self.ask(&FromProcess::RegisterDirectContinuation { object, turn: &turn })
			.await
			.map(drop)
	}
	/// Leave no private request route to a settled turn.
	pub async fn retire_direct_continuation(&self, object: ObjectId, turn: [u8; 32]) -> Result<(), Error> {
		self.ask(&FromProcess::RetireDirectContinuation { object, turn: &turn })
			.await
			.map(drop)
	}
	/// Answer a call with its outcome in the kind's encoding, or with the
	/// one plain line that refuses it.
	pub async fn settle(&self, call: CallId, outcome: Result<&[u8], &str>) -> Result<(), Error> {
		self.ask(&FromProcess::Settle { call, outcome }).await.map(drop)
	}
}

/// One view's hold on a live object its session follows. The session keeps
/// the hold while the view reads it, so a view that stops reading lets go.
pub struct Follow<D> {
	caller: Caller<D>,
	reference: Ref,
}
impl<D: Deadline + Clone> Workspace<D> {
	/// Follow the object a line links, read as the kind the line gave it,
	/// at a depth. However many views want one object, the session follows
	/// it once.
	pub async fn live_following(&self, wanted: &Wanted) -> Result<Follow<D>, Error> {
		self.follow(live::FOLLOWING, wanted, None).await
	}
	/// Follow the object as `live_following` does, through a hold that also
	/// calls the controls its copy names. Only an access that may interact
	/// is answered one.
	pub async fn live_calling(&self, wanted: &Wanted) -> Result<Follow<D>, Error> {
		self.follow(live::CALLING, wanted, None).await
	}
	/// Follow a child selected from a displayed parent copy.
	pub async fn live_child(&self, wanted: &Wanted, parent: ChildStamp, calls: bool) -> Result<Follow<D>, Error> {
		let verb = if calls { live::CALLING } else { live::FOLLOWING };
		self.follow(verb, wanted, Some(parent)).await
	}
	async fn follow(
		&self,
		verb: &'static str,
		wanted: &Wanted,
		parent: Option<ChildStamp>,
	) -> Result<Follow<D>, Error> {
		Ok(Follow {
			caller: self.caller.clone(),
			reference: self.reader(verb, &live::wanted(wanted, parent)).await?,
		})
	}
}
impl<D: Deadline> Follow<D> {
	async fn ask(&self, asked: &FromView<'_>) -> Result<Argument, Error> {
		let (verb, args) = asked.write();
		let unanswered = "the session did not answer for a followed live object";
		self.caller.call(&self.reference, verb, &args, unanswered).await
	}
	/// The object once it is worth reading again: at once the first time,
	/// and then when it changed or its follow stopped. Nothing when neither
	/// happened in the time a read waits, and the view reads again.
	pub async fn read(&self) -> Result<Option<View>, Error> {
		let answer = self.ask(&FromView::Read).await?;
		live::read_view(answer).map_err(|invalid| loam::refusal(invalid.to_string()).into())
	}
	/// Check that the link produced a current copy of the requested kind.
	/// Return the stop reason instead if it ended first, even with a cached
	/// copy. Always release the hold, including on read failure or timeout.
	pub async fn probe(self) -> Result<Option<Stopped>, Error> {
		let read = self
			.caller
			.platform()
			.within(rooms_application::room::authority::REQUEST_TIMEOUT_MS, async {
				loop {
					if let Some(view) = self.read().await?
						&& (view.stopped.is_some() || view.current.is_some())
					{
						return Ok::<_, Error>(view.stopped);
					}
				}
			})
			.await;
		let released = self.release().await;
		let stopped = read.ok_or(Error::Timeout("Checking a live link"))??;
		released?;
		Ok(stopped)
	}
	/// Let the object go now. The session refuses a read in flight and every
	/// read after, and letting go again changes nothing. A view that only
	/// stops reading lets go once the session has waited as long as a
	/// request may take.
	pub async fn release(&self) -> Result<(), Error> {
		self.ask(&FromView::Release).await.map(drop)
	}
	/// Call the control the object's copy names by `control`. The answer
	/// is the outcome its host gave. A refused call changed nothing, and a
	/// hold from `live_following` refuses every call.
	pub async fn call(&self, stamp: ControlStamp, control: Held, verb: Word, body: &[u8]) -> Result<Vec<u8>, Error> {
		let answer = self
			.ask(&FromView::Call {
				stamp,
				control,
				verb,
				body,
			})
			.await?;
		live::read_outcome(answer).map_err(|invalid| loam::refusal(invalid.to_string()).into())
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use std::{
		cell::Cell,
		pin::pin,
		task::{Context, Poll, Waker},
	};

	/// After a refused attach, ask for the desk once more with the session
	/// answering `again`, attach with it answering `at`, and count each ask
	/// and attach.
	fn after_refusal(again: Result<u8, &str>, at: Result<(), &str>) -> (Result<u8, String>, usize, usize) {
		let (asks, attaches) = (Cell::new(0), Cell::new(0));
		let ask = async || {
			asks.set(asks.get() + 1);
			again.map_err(|why| loam::refusal(why).into())
		};
		let attach = async |desk: u8| {
			attaches.set(attaches.get() + 1);
			at.map(|()| desk).map_err(|why| loam::refusal(why).into())
		};
		let refused = loam::refusal("first").into();
		let again = pin!(attach_once_more(refused, ask, attach));
		let Poll::Ready(again) = again.poll(&mut Context::from_waker(Waker::noop())) else {
			panic!("answers that are ready at once settle at once");
		};
		(again.map_err(|error| error.to_string()), asks.get(), attaches.get())
	}

	#[test]
	fn a_refused_attach_asks_once_more_and_attaches_once_more() {
		let said = |why: &str| Err(loam::refusal(why).to_string());
		// The desk was retired: the process attaches at the one answered now.
		assert_eq!(after_refusal(Ok(2), Ok(())), (Ok(2), 1, 1));
		// The place stands, so the session's latest refusal is the answer.
		assert_eq!(after_refusal(Ok(1), Err("second")), (said("second"), 1, 1));
		// A second ask that fails leaves the first refusal as the cause.
		assert_eq!(after_refusal(Err("lost"), Ok(())), (said("first"), 1, 0));
	}
}
