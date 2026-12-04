//! Admission of views and creation of attempts through their selected route.
use super::{
	Ask, Attempt, ChildStamp, Effects, Follow, FollowId, Following, Handles, MAX_FOLLOWS, Phase, Reading, RefCell,
	Refusal, Wanted,
};

impl<H: Handles> Following<H> {
	/// One more view wants an object. `ask` starts the work that asks its
	/// host. It runs for a new request or a follow that stopped and can be
	/// retried. A fresh view of a remembered publication also asks its host.
	/// A follow asked again can show the previous display while it refreshes.
	pub fn want(
		&mut self,
		wanted: Wanted,
		ask: impl FnOnce(Attempt, Ask<H::Reference>) -> H::Asking,
		out: &mut Effects<H>,
	) -> Result<(FollowId, H::Wake), Refusal> {
		self.want_from(wanted, None, ask, out)
	}

	/// Open a child through the copy the viewer selected it from.
	pub fn want_child(
		&mut self,
		wanted: Wanted,
		parent: ChildStamp,
		ask: impl FnOnce(Attempt, Ask<H::Reference>) -> H::Asking,
		out: &mut Effects<H>,
	) -> Result<(FollowId, H::Wake), Refusal> {
		self.want_from(wanted, Some(parent), ask, out)
	}

	fn want_from(
		&mut self,
		wanted: Wanted,
		from: Option<ChildStamp>,
		ask: impl FnOnce(Attempt, Ask<H::Reference>) -> H::Asking,
		out: &mut Effects<H>,
	) -> Result<(FollowId, H::Wake), Refusal> {
		if self.vacancies() == 0 {
			return Err(Refusal::Full);
		}
		let kind = self.kinds.iter().find(|kind| kind.word() == wanted.reads_as().as_str());
		let kind = kind.copied().ok_or(Refusal::Kind)?;
		let parent = self.parent_reference(&wanted, from)?;
		let binding = parent.map(|(binding, _)| binding);
		let full = self.follows.len() - self.remembered.len() == MAX_FOLLOWS;
		let key = (wanted, binding);
		let existing = self.by.get(&key).copied();
		if let Some(id) = existing {
			let held = self.follows.get(&id).ok_or(Refusal::Follow)?;
			// A remembered follow takes a place again with its first view.
			if held.views == 0 && full {
				return Err(Refusal::Full);
			}
			let again = matches!(held.phase, Phase::Stopped(why) if held.views == 0 || !why.remembered());
			let asked = if again {
				Some((Self::asked(&key.0, parent), self.new_attempt(id)?))
			} else {
				None
			};
			let held = self.follows.get_mut(&id).ok_or(Refusal::Follow)?;
			if held.views == 0 {
				self.remembered.retain(|kept| *kept != id);
			}
			if let Some((asked, attempt)) = asked {
				held.replacement = held.reading.copy().revision().is_some().then(|| Reading::new(&kind));
				held.reading.restart();
				held.attempt = attempt;
				held.phase = Phase::Following {
					asking: ask(attempt, asked),
					reached: None,
					confirmed: false,
				};
				out.woke.push(held.wake.clone());
			}
			held.views += 1;
			return Ok((id, held.wake.clone()));
		}
		let reading = Reading::new(&kind);
		if full {
			return Err(Refusal::Full);
		}
		let asked = Self::asked(&key.0, parent);
		let id = FollowId(self.next);
		let attempt = self.new_attempt(id)?;
		self.next = self.next.checked_add(1).ok_or(Refusal::Full)?;
		let (wake, asking) = (H::Wake::default(), ask(attempt, asked));
		self.by.insert(key.clone(), id);
		let follow = Follow {
			key,
			attempt,
			views: 1,
			reading,
			replacement: None,
			encoded: RefCell::new(None),
			phase: Phase::Following {
				asking,
				reached: None,
				confirmed: false,
			},
			wake: wake.clone(),
		};
		self.follows.insert(id, follow);
		Ok((id, wake))
	}
}
