//! The source: one live object's state, its revision, and its followers.
//!
//! The source is the only writer. It accepts a change or refuses it whole,
//! and it never waits on a follower. Each follower has a bounded number of
//! sends in flight. One past that bound gets nothing more until its sends
//! settle, and then one fresh snapshot.
use super::{Follow, Live, Snapshot, Step};
use alloc::vec::Vec;

/// The most followers one object admits. A room of readers follows a linked
/// object at brief depth, so this is the largest audience that sees it live.
pub const MAX_FOLLOWERS: usize = 256;
/// The most sends one follower may leave unsettled. It is small because a
/// follower that settles nothing is not reading, and a snapshot costs less
/// than a queue.
pub const MAX_IN_FLIGHT: u8 = 4;

/// One follower, named by the source that admitted it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct FollowerId(u64);

/// The source has as many followers as it admits.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Crowded;
impl core::fmt::Display for Crowded {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str("this object has as many followers as it admits")
	}
}
impl core::error::Error for Crowded {}

/// One step and every follower it goes to. Followers of equal shares at equal
/// depth get the same step, so it is projected and encoded once.
#[derive(Debug, PartialEq)]
pub struct Delivery<S: Live> {
	pub step: Step<S::Change>,
	pub to: Vec<FollowerId>,
}

struct Member {
	id: FollowerId,
	in_flight: u8,
	/// Past the bound: owed one snapshot once nothing is in flight.
	behind: bool,
}

struct Group {
	follow: Follow,
	members: Vec<Member>,
}

pub struct Source<S: Live> {
	state: S,
	revision: u64,
	groups: Vec<Group>,
	next: u64,
}

impl<S: Live> Source<S> {
	pub fn new(state: S) -> Result<Self, S::Refusal> {
		state.check_source()?;
		Ok(Self {
			state,
			revision: 0,
			groups: Vec::new(),
			next: 0,
		})
	}
	pub fn state(&self) -> &S {
		&self.state
	}
	pub fn revision(&self) -> u64 {
		self.revision
	}
	pub fn followers(&self) -> usize {
		self.groups.iter().map(|group| group.members.len()).sum()
	}

	/// Admit a follower. The snapshot is its first send and counts as one in
	/// flight until it settles.
	pub fn follow(&mut self, follow: Follow) -> Result<(FollowerId, Snapshot<S>), Crowded> {
		if self.followers() == MAX_FOLLOWERS {
			return Err(Crowded);
		}
		let id = FollowerId(self.next);
		self.next += 1;
		let snapshot = Self::snapshot(&self.state, self.revision, &follow);
		let member = Member {
			id,
			in_flight: 1,
			behind: false,
		};
		match self.groups.iter_mut().find(|group| group.follow == follow) {
			Some(group) => group.members.push(member),
			None => self.groups.push(Group {
				follow,
				members: alloc::vec![member],
			}),
		}
		Ok((id, snapshot))
	}

	/// Let a follower go: it asked to stop, or a send to it failed. Whether it
	/// was a follower is returned so a caller can tell a second call.
	pub fn unfollow(&mut self, id: FollowerId) -> bool {
		let before = self.followers();
		for group in &mut self.groups {
			group.members.retain(|member| member.id != id);
		}
		self.groups.retain(|group| !group.members.is_empty());
		self.followers() != before
	}

	/// Apply one change and add what each follower is owed to `out`, which
	/// the caller sends whatever this returns. Room for the change is made
	/// first, by changes of the kind's choosing that followers also receive.
	/// A refusal changes nothing and adds nothing, for every kind that keeps
	/// the promise `Live::fit` makes.
	pub fn change(&mut self, change: S::Change, out: &mut Vec<Delivery<S>>) -> Result<(), S::Refusal> {
		let room = self.state.fit(&change)?;
		let mut shown: Vec<Vec<S::Change>> = self.groups.iter().map(|_| Vec::new()).collect();
		let mut refusal = None;
		for change in room.into_iter().chain(core::iter::once(change)) {
			let marks: Vec<usize> = shown.iter().map(Vec::len).collect();
			for (group, shown) in self.groups.iter().zip(&mut shown) {
				if group.members.iter().any(|member| !member.behind) {
					self.state.shown_change(&change, &group.follow, shown);
				}
			}
			if let Err(refused) = self.state.apply(change) {
				// A kind whose `fit` promised room it did not make, which
				// `laws::hold` forbids. The room it did make stands, and
				// followers receive it, so every copy still matches.
				for (shown, mark) in shown.iter_mut().zip(marks) {
					shown.truncate(mark);
				}
				refusal = Some(refused);
				break;
			}
			self.revision += 1;
		}
		for (group, changes) in self.groups.iter_mut().zip(shown) {
			if changes.is_empty() {
				continue;
			}
			let mut to = Vec::new();
			for member in group.members.iter_mut().filter(|member| !member.behind) {
				if member.in_flight == MAX_IN_FLIGHT {
					member.behind = true;
				} else {
					member.in_flight += 1;
					to.push(member.id);
				}
			}
			if !to.is_empty() {
				out.push(Delivery {
					step: Step {
						revision: self.revision,
						changes,
					},
					to,
				});
			}
		}
		refusal.map_or(Ok(()), Err)
	}

	/// One send to a follower settled. A follower that fell behind gets one
	/// fresh snapshot once nothing to it is in flight.
	pub fn settled(&mut self, id: FollowerId) -> Option<Snapshot<S>> {
		let group = self
			.groups
			.iter_mut()
			.find(|group| group.members.iter().any(|member| member.id == id))?;
		let member = group.members.iter_mut().find(|member| member.id == id)?;
		member.in_flight = member.in_flight.saturating_sub(1);
		if !member.behind || member.in_flight != 0 {
			return None;
		}
		member.behind = false;
		member.in_flight = 1;
		Some(Self::snapshot(&self.state, self.revision, &group.follow))
	}

	fn snapshot(state: &S, revision: u64, follow: &Follow) -> Snapshot<S> {
		Snapshot {
			revision,
			state: state.shown(follow),
		}
	}
}
