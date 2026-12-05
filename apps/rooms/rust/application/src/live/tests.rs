//! The source and the copy, proved with a kind small enough to read whole: a
//! tape of at most four marks, of which a brief follower holds the last.
use super::{
	Copied, Crowded, Depth, Detail, Follow, Live, Numbers, Retired, Snapshot, Source, Step, fixtures,
	laws::{self, Dice},
	source::{MAX_FOLLOWERS, MAX_IN_FLIGHT},
};
use alloc::{vec, vec::Vec};
use serde::{Deserialize, Serialize};

const ROOM: usize = 4;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Tape(Vec<u8>);

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
enum Mark {
	Push(u8),
	Drop,
}

impl Live for Tape {
	const KIND: &'static str = "tape";
	/// A snapshot of a full tape with the longest numbers.
	const MAX_SENT_BYTES: usize = 96;
	/// A push of the longest number.
	const MAX_CHANGE_BYTES: usize = 16;
	type Change = Mark;
	type Refusal = &'static str;

	fn check(&self) -> Result<(), &'static str> {
		if self.0.len() > ROOM {
			Err("past its room")
		} else {
			Ok(())
		}
	}
	fn apply(&mut self, change: Mark) -> Result<(), &'static str> {
		match change {
			Mark::Push(0) => Err("a zero mark"),
			Mark::Push(_) if self.0.len() == ROOM => Err("full"),
			Mark::Push(mark) => {
				self.0.push(mark);
				Ok(())
			}
			Mark::Drop if self.0.is_empty() => Err("empty"),
			Mark::Drop => {
				self.0.remove(0);
				Ok(())
			}
		}
	}
	/// A tape has no producer to lose.
	fn lost(&self) -> Option<Mark> {
		None
	}
	fn held(&self, _: &mut Numbers) {}
	fn change_held(_: &Mark, _: &mut Numbers) {}
	fn fit(&self, change: &Mark) -> Result<Vec<Mark>, &'static str> {
		match change {
			Mark::Push(0) => Err("a zero mark"),
			Mark::Push(_) if self.0.len() == ROOM => Ok(vec![Mark::Drop]),
			_ => Ok(Vec::new()),
		}
	}
	fn shown(&self, follow: &Follow) -> Self {
		match follow.depth {
			Depth::Whole => self.clone(),
			Depth::Brief => Self(self.0.last().copied().into_iter().collect()),
		}
	}
	fn shown_change(&self, change: &Mark, follow: &Follow, out: &mut Vec<Mark>) {
		match (follow.depth, change) {
			(Depth::Whole, _) => out.push(change.clone()),
			(Depth::Brief, Mark::Push(_)) => {
				if !self.0.is_empty() {
					out.push(Mark::Drop);
				}
				out.push(change.clone());
			}
			(Depth::Brief, Mark::Drop) => {
				if self.0.len() <= 1 {
					out.push(Mark::Drop);
				}
			}
		}
	}
}

fn follow(depth: Depth) -> Follow {
	fixtures::follow(Detail::Full, &[], depth)
}

#[test]
fn every_hosted_kind_is_named_by_a_word() {
	for kind in super::kind::KINDS {
		assert!(crate::word::shaped(kind.word()), "{}", kind.word());
	}
}

#[test]
fn the_laws_hold_for_the_tape() {
	for seed in 0..64 {
		let mut dice = Dice::new(seed);
		let changes = (0..200).map(|_| match dice.below(8) {
			0 => Mark::Push(0),
			1 | 2 => Mark::Drop,
			_ => Mark::Push(1 + dice.below(200) as u8),
		});
		let tally = laws::hold(
			Tape(Vec::new()),
			&[follow(Depth::Brief), follow(Depth::Whole)],
			changes.collect::<Vec<_>>(),
		);
		assert!(
			tally.accepted > 100 && tally.refused > 0 && tally.room > 0,
			"seed {seed}: {tally:?}"
		);
	}
}

#[test]
fn a_refused_change_changes_nothing_and_sends_nothing() {
	let mut source = Source::new(Tape(vec![1])).unwrap();
	let (reader, _) = source.follow(follow(Depth::Whole)).unwrap();
	let mut out = Vec::new();
	assert_eq!(source.change(Mark::Push(0), &mut out), Err("a zero mark"));
	assert!(out.is_empty());
	assert_eq!((source.state(), source.revision()), (&Tape(vec![1]), 0));
	source.change(Mark::Push(2), &mut out).unwrap();
	assert_eq!(out.len(), 1);
	assert_eq!(out[0].to, [reader]);
	assert_eq!(
		out[0].step,
		Step {
			revision: 1,
			changes: vec![Mark::Push(2)]
		}
	);
}

#[test]
fn making_room_reaches_followers_as_changes_in_one_step() {
	let mut source = Source::new(Tape(vec![1, 2, 3, 4])).unwrap();
	let (_, snapshot) = source.follow(follow(Depth::Whole)).unwrap();
	let copy = Copied::new(snapshot).unwrap();
	let mut out = Vec::new();
	source.change(Mark::Push(5), &mut out).unwrap();
	assert_eq!(
		out[0].step,
		Step {
			revision: 2,
			changes: vec![Mark::Drop, Mark::Push(5)]
		}
	);
	let copy = copy.step(out.remove(0).step).unwrap();
	assert_eq!((copy.state(), copy.revision()), (source.state(), 2));
}

#[test]
fn followers_of_equal_shares_at_equal_depth_get_one_step() {
	let mut source = Source::new(Tape(Vec::new())).unwrap();
	let (first, _) = source.follow(follow(Depth::Brief)).unwrap();
	let (second, _) = source.follow(follow(Depth::Brief)).unwrap();
	let (whole, _) = source.follow(follow(Depth::Whole)).unwrap();
	let mut out = Vec::new();
	source.change(Mark::Push(9), &mut out).unwrap();
	assert_eq!(out.len(), 2);
	assert_eq!(out[0].to, [first, second]);
	assert_eq!(out[1].to, [whole]);
}

#[test]
fn a_follower_past_the_bound_gets_one_fresh_snapshot_and_slows_no_one() {
	let mut source = Source::new(Tape(Vec::new())).unwrap();
	let (slow, _) = source.follow(follow(Depth::Whole)).unwrap();
	let (quick, snapshot) = source.follow(follow(Depth::Whole)).unwrap();
	let mut quick_copy = Copied::new(snapshot).unwrap();
	assert_eq!(source.settled(quick), None);
	let mut out = Vec::new();
	// The slow follower settles nothing. Its snapshot is one send in flight,
	// so it has room for three steps and misses every one after.
	for mark in 1..=10u8 {
		source.change(Mark::Push(mark), &mut out).unwrap();
		let delivery = out.remove(0);
		assert!(out.is_empty());
		assert_eq!(delivery.to.contains(&slow), mark < MAX_IN_FLIGHT, "mark {mark}");
		assert!(delivery.to.contains(&quick));
		quick_copy = quick_copy.step(delivery.step).unwrap();
		assert_eq!(source.settled(quick), None);
		assert_eq!(quick_copy.state(), source.state());
	}
	for _ in 1..MAX_IN_FLIGHT {
		assert_eq!(source.settled(slow), None);
	}
	let fresh = source.settled(slow).unwrap();
	assert_eq!(
		fresh,
		Snapshot {
			revision: source.revision(),
			state: source.state().clone()
		}
	);
	// The snapshot is in flight, and the follower is current again.
	source.change(Mark::Push(11), &mut out).unwrap();
	assert!(out[0].to.contains(&slow));
	assert_eq!(source.settled(slow), None);
}

#[test]
fn a_source_admits_a_bounded_number_of_followers() {
	let mut source = Source::new(Tape(Vec::new())).unwrap();
	let ids: Vec<_> = (0..MAX_FOLLOWERS)
		.map(|_| source.follow(follow(Depth::Brief)).unwrap().0)
		.collect();
	assert_eq!(source.follow(follow(Depth::Brief)).unwrap_err(), Crowded);
	assert!(source.unfollow(ids[3]));
	assert!(!source.unfollow(ids[3]));
	assert_eq!(source.followers(), MAX_FOLLOWERS - 1);
	source.follow(follow(Depth::Whole)).unwrap();
	assert_eq!(source.settled(ids[3]), None);
}

#[test]
fn a_copy_is_retired_by_a_send_that_does_not_apply() {
	let copy = || {
		Copied::new(Snapshot {
			revision: 5,
			state: Tape(vec![1]),
		})
		.unwrap()
	};
	let step = |revision, changes| Step { revision, changes };
	assert_eq!(copy().step(step(5, vec![Mark::Push(2)])), Err(Retired::Stale));
	assert_eq!(
		copy().step(step(6, vec![Mark::Push(0)])),
		Err(Retired::Refused("a zero mark"))
	);
	assert_eq!(copy().step(step(9, vec![Mark::Push(2)])).unwrap().revision(), 9);
	let snapshot = |revision, state| Snapshot { revision, state };
	assert_eq!(copy().replace(snapshot(4, Tape(Vec::new()))), Err(Retired::Stale));
	assert_eq!(
		copy().replace(snapshot(6, Tape(vec![1; ROOM + 1]))),
		Err(Retired::Refused("past its room"))
	);
	assert_eq!(
		copy().replace(snapshot(5, Tape(vec![7]))).unwrap().state(),
		&Tape(vec![7])
	);
	assert_eq!(
		Copied::new(snapshot(0, Tape(vec![1; ROOM + 1]))),
		Err(Retired::Refused("past its room"))
	);
}
