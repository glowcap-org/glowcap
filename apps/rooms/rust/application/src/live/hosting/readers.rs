//! What a reader does through a share: follow an object and call a control.
//!
//! A reader holds a share's link or a reference a send carried, and each
//! names a reach. A link leads to the object its share is of. A number
//! leads somewhere only while a send has shown it through the share and the
//! share still shows it. Its object's kind says where: to a control, or to
//! another object, which is the one opened under it. Nothing above that
//! number is asked again, so a reader keeps what it follows of an object
//! until the object is withdrawn or the share ends.
use super::bindings::Target;
use super::{
	Call, CallId, Calls, Delivery, Effects, Follower, Handles, Hosting, MAX_CONNECTION_FOLLOWS, MAX_FOLLOWS,
	MAX_SHARE_FOLLOWS, ObjectId, Reach, Refusal,
};
use crate::{
	live::{
		Depth, Follow, FollowerId, Held, Share,
		hosted::{Outgoing, Sends},
	},
	word::Word,
};
use alloc::vec::Vec;

impl<H: Handles> Hosting<H> {
	/// Follow the object a reach leads to, as its share shows it. The first
	/// send is owed with the rest. The answer names the object's kind, which
	/// says how its sends read. One share holds a bounded count of follows,
	/// counted over every follow the session has. `same` picks the follows
	/// that came over the same connection as this one, and one connection
	/// holds at most `MAX_CONNECTION_FOLLOWS`. `inbox` is made only when the
	/// table takes the follow.
	pub fn follow(
		&mut self,
		reach: Reach,
		depth: Depth,
		same: impl Fn(&H::Inbox) -> bool,
		inbox: impl FnOnce() -> H::Inbox,
		out: &mut Effects<H>,
	) -> Result<(FollowerId, &'static str), Refusal> {
		let (object, shown) = self.led(&reach)?;
		let through = self.followers.values().filter(|held| held.share == reach.share);
		if self.followers.len() == MAX_FOLLOWS || through.count() >= MAX_SHARE_FOLLOWS {
			return Err(Refusal::Full);
		}
		if self.followers.values().filter(|held| same(&held.inbox)).count() >= MAX_CONNECTION_FOLLOWS {
			return Err(Refusal::Full);
		}
		let follow = Follow {
			share: shown.clone(),
			depth,
		};
		let entry = self.objects.get_mut(&object).ok_or(Refusal::Object)?;
		let (id, first) = entry.object.follow(follow).map_err(Refusal::Hosted)?;
		let kind = entry.object.kind();
		let (share, inbox) = (reach.share, inbox());
		self.followers.insert(
			(object, id),
			Follower {
				share,
				inbox,
				via: reach,
			},
		);
		out.sends.push((object, first));
		Ok((id, kind))
	}
	/// Let go each follower that came by a reach and that `is` picks by
	/// where its sends go. The session picked them, so their inboxes are not
	/// handed back. True when one went.
	pub fn unfollow(&mut self, reach: Reach, is: impl Fn(&H::Inbox) -> bool) -> bool {
		let picked = self
			.followers
			.iter()
			.filter(|(_, held)| held.via == reach && is(&held.inbox));
		let ids: Vec<(ObjectId, FollowerId)> = picked.map(|(key, _)| *key).collect();
		for (object, id) in &ids {
			self.let_go(*object, *id);
		}
		!ids.is_empty()
	}
	/// End one follow, and hand back where its sends went. The session ends
	/// the follow of an inbox it can no longer send to.
	pub fn let_go(&mut self, object: ObjectId, follower: FollowerId) -> Option<H::Inbox> {
		if let Some(entry) = self.objects.get_mut(&object) {
			entry.object.unfollow(follower);
		}
		self.followers.remove(&(object, follower)).map(|held| held.inbox)
	}
	/// One send to a follower settled.
	pub fn settled(&mut self, object: ObjectId, follower: FollowerId, out: &mut Effects<H>) {
		let Some(entry) = self.objects.get_mut(&object) else {
			return;
		};
		let mut sends = Sends::default();
		entry.object.settled(follower, &mut sends);
		self.sent(object, sends, out);
	}
	/// Where a send goes and what goes beside it. `mint` makes the
	/// reference for a number no send has shown through the share before,
	/// and a follower whose reference cannot be made is let go. A follower
	/// let go since the send was owed gets nothing.
	pub fn deliver(
		&mut self,
		object: ObjectId,
		send: &Outgoing,
		mut mint: impl FnMut(Reach) -> Option<H::Reference>,
		out: &mut Effects<H>,
	) -> Vec<Delivery<H>> {
		let mut deliveries = Vec::with_capacity(send.to.len());
		for follower in &send.to {
			let Some(held) = self.followers.get(&(object, *follower)) else {
				continue;
			};
			let (share, inbox) = (held.share, held.inbox.clone());
			let mut beside = Vec::with_capacity(send.held.len());
			for number in &send.held {
				let Some(reference) = self.issue(share, object, *number, send.revision, &mut mint) else {
					break;
				};
				beside.push(reference);
			}
			if beside.len() == send.held.len() {
				deliveries.push(Delivery {
					follower: *follower,
					inbox,
					beside,
				});
			} else {
				let inbox = self.let_go(object, *follower);
				out.dropped.extend(inbox.map(|inbox| (inbox, Refusal::Full)));
			}
		}
		deliveries
	}

	/// The object a reach leads to, and what its share shows of it.
	fn led(&self, reach: &Reach) -> Result<(ObjectId, &Share), Refusal> {
		let shared = self.shares.get(&reach.share).ok_or(Refusal::Share)?;
		let object = match reach.held {
			None => (shared.object == reach.object).then_some(reach.object),
			Some(_) => match self.bound(*reach) {
				Some(Target::Child(child)) => Some(*child),
				_ => None,
			},
		};
		Ok((object.ok_or(Refusal::Object)?, &shared.shown))
	}

	/// Call the control a reach leads to. The call waits for the object's
	/// process, which alone says what the verb means, and `answer` comes
	/// back from `settle` or in a later change's refusals. A call the table
	/// refuses hands its answer straight back with why. `now` is when it was
	/// asked, which its bound counts from.
	pub fn call(
		&mut self,
		reach: Reach,
		verb: Word,
		body: Vec<u8>,
		answer: H::Answer,
		now: u64,
	) -> Result<CallId, (Refusal, H::Answer)> {
		let id = CallId(self.mint());
		match self.callable(&reach, body.len()) {
			Ok((control, calls)) => {
				let call = Call {
					id,
					share: reach.share,
					object: reach.object,
					control,
					verb,
					body,
				};
				calls.push(call, answer, now);
				Ok(id)
			}
			Err(why) => Err((why, answer)),
		}
	}
	/// The control a reach leads to, and the calls of the process a call to
	/// it waits for, with room for one more. A process that has gone is the
	/// cause even when the object it left names no control.
	fn callable(&mut self, reach: &Reach, bytes: usize) -> Result<(Held, &mut Calls<H::Answer>), Refusal> {
		Call::fits(bytes)?;
		if !self.shares.contains_key(&reach.share) {
			return Err(Refusal::Share);
		}
		let control = reach.held.ok_or(Refusal::Object)?;
		let owner = self.objects.get(&reach.object).ok_or(Refusal::Object)?.owner;
		let shown = matches!(self.bound(*reach), Some(Target::Control(_)));
		let held = self.process(owner).map_err(|_| Refusal::Gone)?;
		if !shown {
			return Err(Refusal::Object);
		}
		if held.calls.full() {
			return Err(Refusal::Full);
		}
		Ok((control, &mut held.calls))
	}
}
