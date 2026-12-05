//! Shares of an object, each with the link its readers reach it by.
//!
//! A process may name a share. A later share by the same name, from the same
//! process or from one that took its place after it went away, replaces it:
//! whoever followed through it is let go, and the new share takes over the
//! same link. Nothing is published again. A name a process still attached holds is refused to
//! another, so two running processes never take one link from each other.
use super::{Effects, Handles, Hosting, MAX_SHARES, ObjectId, ProcessId, Reach, Refusal, ShareId, Shared};
use crate::live::Share;

impl<H: Handles> Hosting<H> {
	/// Share an object, by `named` if the process names it. `link` names a
	/// new share to its readers once the table has admitted it, and a link
	/// that cannot be made shares nothing. A share that replaces another
	/// takes over its link: `rebind` points that link at the new share, which
	/// cannot fail.
	#[expect(
		clippy::too_many_arguments,
		reason = "`link` and `rebind` are the two ways a share gets its link"
	)]
	pub fn share<E>(
		&mut self,
		process: ProcessId,
		object: ObjectId,
		shown: Share,
		named: Option<H::Name>,
		link: impl FnOnce(Reach) -> Result<H::Link, E>,
		rebind: impl FnOnce(Reach, &H::Link),
		out: &mut Effects<H>,
	) -> Result<Result<ShareId, E>, Refusal> {
		self.owned(process, object)?;
		let replaced = match &named {
			Some(name) => self.replaceable(process, name)?,
			None => None,
		};
		let others = self
			.shares
			.iter()
			.filter(|(id, shared)| shared.object == object && Some(**id) != replaced);
		if others.count() == MAX_SHARES {
			return Err(Refusal::Full);
		}
		let id = ShareId(self.mint());
		let reach = Reach::root(id, object);
		let link = match replaced {
			Some(old) => {
				let held = self.remove_share(old, out).ok_or(Refusal::Share)?;
				self.end(|through, _| through == old, &Refusal::Replaced, out);
				rebind(reach, &held);
				held
			}
			None => match link(reach) {
				Ok(link) => link,
				Err(error) => return Ok(Err(error)),
			},
		};
		let shared = Shared {
			lifetime: None,
			object,
			shown,
			named,
			link,
		};
		self.shares.insert(id, shared);
		Ok(Ok(id))
	}
	/// The share `name` names, which `process` may replace: its own, or one
	/// whose process is gone.
	fn replaceable(&self, process: ProcessId, name: &H::Name) -> Result<Option<ShareId>, Refusal> {
		let Some((id, shared)) = self
			.shares
			.iter()
			.find(|(_, shared)| shared.named.as_ref() == Some(name))
		else {
			return Ok(None);
		};
		let holder = self.objects.get(&shared.object).map(|entry| entry.owner);
		match holder {
			Some(holder) if holder != process && self.attached(holder).is_some() => Err(Refusal::Named),
			_ => Ok(Some(*id)),
		}
	}
	/// End a share. Whoever follows through it is let go.
	pub fn unshare(&mut self, process: ProcessId, share: ShareId, out: &mut Effects<H>) -> Result<(), Refusal> {
		let object = self.shares.get(&share).ok_or(Refusal::Share)?.object;
		self.owned(process, object)?;
		self.end(|through, _| through == share, &Refusal::Share, out);
		if let Some(link) = self.remove_share(share, out) {
			out.withdrawn.push(link);
		}
		Ok(())
	}
}
