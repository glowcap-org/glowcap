//! What the session does after a change to the table.
use super::{Job, Out, Owner, deferred, job::Taken};
use glowcap::loam;
use rooms_application::{
	live::{
		hosted::Outgoing,
		hosting::{Delivery, Effects, ObjectId, Refusal},
		wire::pages,
	},
	room::authority::REQUEST_TIMEOUT_MS,
};
use rooms_glowcap::{
	client::{Deadline, Tasks},
	live::{self as wire, Page},
};

impl<P: Tasks + Deadline + Clone + 'static> Owner<P> {
	/// Do everything a change answered, and everything doing it answers.
	pub(super) fn apply(&self, mut out: Out<P>) {
		while !out.is_empty() {
			let Effects {
				sends,
				dropped,
				withdrawn,
				ended,
				refused,
			} = std::mem::take(&mut out);
			for (object, send) in sends {
				self.send(object, &send, &mut out);
			}
			for (inbox, why) in dropped {
				if let Err(error) = self.host.tell(&inbox.to, wire::ENDED, &wire::ended(&why.to_string())) {
					self.report("tell a live object's reader its follow ended", &error);
				}
			}
			for link in withdrawn {
				if let Err(error) = self.host.remove_durable(&link.name) {
					self.report("withdraw a live object's link", &error);
				}
			}
			for mut answer in ended {
				self.answer(&mut answer, Ok(glowcap::Argument::Void));
			}
			for (mut answer, why) in refused {
				self.answer(&mut answer, Err(why.into()));
			}
		}
	}
	/// Send one send to each follower it is owed to. Its pages are written
	/// once. A wait ends before its settle reaches the table, so a follower
	/// the table sends to has a free one. One that has none is let go and
	/// told. One that cannot be sent to is let go and cannot
	/// be told, and why is reported.
	fn send(&self, object: ObjectId, send: &Outgoing, out: &mut Out<P>) {
		let mint = |reach| match self.host.spawn(super::actors::reader(self.this.clone(), move || reach)) {
			Ok(reference) => Some(reference),
			Err(error) => {
				self.report("make a live object's reference", &error);
				None
			}
		};
		let deliveries = self.table.borrow_mut().deliver(object, send, mint, out);
		let mut written: Vec<Page> = pages(&send.bytes).map(|(page, last)| Page::new(page, last)).collect();
		for delivery in deliveries {
			let follower = delivery.follower;
			let Some(permit) = delivery.inbox.taking.permit() else {
				self.report(
					"wait for a live object's reader",
					&loam::refusal(Refusal::Full.to_string()),
				);
				let inbox = self.table.borrow_mut().let_go(object, follower);
				out.dropped.extend(inbox.map(|inbox| (inbox, Refusal::Full)));
				continue;
			};
			if let Err(error) = self.deliver(object, &mut written, delivery, permit) {
				self.report("send to a live object's reader", &error);
				drop(self.table.borrow_mut().let_go(object, follower));
			}
		}
	}
	/// Send the pages to one follower and wait one request bound for it to
	/// take the last. One that takes longer is let go and told.
	fn deliver(
		&self,
		object: ObjectId,
		written: &mut [Page],
		delivery: Delivery<super::Handles<P>>,
		permit: deferred::Permit<P>,
	) -> glowcap::Result<()> {
		let Delivery {
			follower,
			inbox,
			beside,
		} = delivery;
		let (last, before) = written
			.split_last_mut()
			.ok_or_else(|| loam::refusal("a send to a live object's reader has no pages"))?;
		for page in before {
			self.host.tell(&inbox.to, wire::SEND, page.beside(&[]))?;
		}
		let taken = self.host.send(&inbox.to, wire::SEND, last.beside(&beside));
		let (this, platform) = (self.this.clone(), self.platform.clone());
		permit.run(&self.platform, async move {
			let reporter = this.clone();
			let taking = async move {
				match taken.await {
					Ok(_) => Taken::Yes,
					Err(error) => {
						if let Some(owner) = reporter.upgrade() {
							owner.report("settle a live object's send to its reader", &error);
						}
						Taken::Unreached
					}
				}
			};
			let taken = platform.within(REQUEST_TIMEOUT_MS, taking).await.unwrap_or(Taken::Late);
			if let Some(owner) = this.upgrade() {
				owner.push(Job::Settled {
					object,
					follower,
					taken,
				});
			}
		});
		Ok(())
	}
}
