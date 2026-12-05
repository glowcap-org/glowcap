//! The laws every kind of live object keeps, as one check a kind's tests run.
//!
//! `hold` drives a source and one copy per follow through a sequence of
//! changes, valid or not, and stops at the first thing a law forbids.
use super::{
	Controls, Copied, Depth, Detail, Follow, Live, Sent, Share, Snapshot, Source, Step,
	hosted::{self, Refused},
	wire::{Assembly, Invalid, Received, pages},
};
use alloc::{vec, vec::Vec};

/// How many of the changes a run offered were accepted and refused, so a
/// test can tell a generator that only ever produced refusals.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Tally {
	pub accepted: usize,
	pub refused: usize,
	/// Changes the source made of its own to make room for an accepted one.
	pub room: u64,
}

impl core::iter::Sum for Tally {
	fn sum<I: Iterator<Item = Self>>(runs: I) -> Self {
		runs.fold(Self::default(), |total, run| Self {
			accepted: total.accepted + run.accepted,
			refused: total.refused + run.refused,
			room: total.room + run.room,
		})
	}
}

/// A follow at each detail and each depth for each of `controls`, which is
/// every way a kind's state is shown.
pub fn follows(controls: &[Controls]) -> Vec<Follow> {
	let mut follows = Vec::new();
	for detail in [Detail::Outline, Detail::Full] {
		for controls in controls {
			for depth in [Depth::Brief, Depth::Whole] {
				let share = Share {
					detail,
					controls: controls.clone(),
				};
				follows.push(Follow { share, depth });
			}
		}
	}
	follows
}

/// Read the send `bytes` hold as a follower does: page by page, with
/// `beside` next to the last.
pub fn read<S: Live, R: Clone>(bytes: &[u8], beside: &[R]) -> Result<Received<S, R>, Invalid> {
	let mut parts: Vec<_> = pages(bytes).collect();
	if parts.is_empty() {
		parts.push((bytes, true));
	}
	let mut assembly = Assembly::<S>::default();
	for (page, last) in parts {
		let beside = if last { beside.to_vec() } else { Vec::new() };
		match assembly.push(page, last, beside)? {
			Some(received) => {
				assert!(last, "a send was answered before its last page");
				return Ok(received);
			}
			None => assert!(!last, "the last page answered nothing"),
		}
		assert!(
			assembly.gathered() <= S::MAX_SENT_BYTES,
			"a reader held more than its bound"
		);
	}
	panic!("a send had no last page");
}

/// Hold the replay, projection, and bounds laws over `changes`.
///
/// After every change each copy equals what its follow shows of the source,
/// which is the projection law, and it got there only by a snapshot and
/// steps, which is the replay law. Every state passes its kind's check, and
/// every accepted change fits its kind's change bound, which is the bounds
/// law. A refused change leaves the source as it was and sends
/// nothing. Every snapshot and step a copy takes went through the kind's
/// encoding first, so a copy holds what a reader of the bytes would. At the
/// end the object loses its producer and must close.
pub fn hold<S: Live>(initial: S, follows: &[Follow], changes: impl IntoIterator<Item = S::Change>) -> Tally {
	let mut source = match Source::new(initial) {
		Ok(source) => source,
		Err(refusal) => panic!("the initial state is refused: {refusal:?}"),
	};
	let mut copies = Vec::new();
	for follow in follows {
		let (id, snapshot) = match source.follow(follow.clone()) {
			Ok(admitted) => admitted,
			Err(crowded) => panic!("{crowded}"),
		};
		assert_eq!(source.settled(id), None);
		let Sent::Snapshot(snapshot) = travel(Sent::<S>::Snapshot(snapshot)) else {
			panic!("a snapshot read back as a step");
		};
		copies.push((id, follow, Some(retire(Copied::new(snapshot)))));
	}
	let mut tally = Tally::default();
	let mut deliveries = Vec::new();
	for change in changes {
		let before = (source.state().clone(), source.revision());
		let offered = change.clone();
		match source.change(change, &mut deliveries) {
			Ok(()) => tally.accepted += 1,
			Err(_) => {
				tally.refused += 1;
				assert_eq!(source.state(), &before.0, "a refused change left its mark: {offered:?}");
				assert_eq!(source.revision(), before.1, "a refused change counted as a revision");
				assert!(deliveries.is_empty(), "a refused change was sent: {offered:?}");
				continue;
			}
		}
		assert!(source.revision() > before.1, "an accepted change is a revision");
		tally.room += source.revision() - before.1 - 1;
		if let Err(refusal) = source.state().check() {
			panic!("an accepted change broke the kind's bounds ({refusal:?}): {offered:?}");
		}
		if let Err(refused) = hosted::change::<S>(&offered) {
			panic!("an accepted change passed its kind's change bound ({refused}): {offered:?}");
		}
		for delivery in deliveries.drain(..) {
			let Sent::Step(step) = travel(Sent::<S>::Step(delivery.step)) else {
				panic!("a step read back as a snapshot");
			};
			for (id, _, copy) in &mut copies {
				if delivery.to.contains(id) {
					*copy = copy.take().map(|copy| retire(copy.step(step.clone())));
					assert_eq!(
						source.settled(*id),
						None,
						"a follower that settles every send is never behind"
					);
				}
			}
		}
		for (_, follow, copy) in &copies {
			let Some(copy) = copy else { continue };
			let shown = source.state().shown(follow);
			assert_eq!(
				copy.state(),
				&shown,
				"a copy differs from its source after {offered:?} for {follow:?}"
			);
			if let Err(refusal) = shown.check() {
				panic!("a follow shows a state its kind refuses ({refusal:?}) for {follow:?}");
			}
		}
	}
	// A producer that goes away closes the object, and only once.
	if let Some(change) = source.state().lost() {
		if let Err(refusal) = source.change(change, &mut deliveries) {
			panic!("a kind refused its own closing: {refusal:?}");
		}
		assert!(source.state().closed(), "an object lost its producer and stayed open");
	}
	// A whole state travels too, at whatever size the run left it.
	for follow in follows {
		travel(Sent::<S>::Snapshot(Snapshot {
			revision: source.revision(),
			state: source.state().shown(follow),
		}));
	}
	tally
}

/// Hold a kind's change bound to `widest`, the widest change it accepts. A
/// process writes it within the bound, a session reads it back whole padded
/// to the bound, and one byte past the bound is refused before it is read.
pub fn change_bound<S: Live>(widest: &S::Change) {
	let mut bytes = match hosted::change::<S>(widest) {
		Ok(bytes) => bytes,
		Err(refused) => panic!("the widest change passed its kind's bound ({refused}): {widest:?}"),
	};
	bytes.resize(S::MAX_CHANGE_BYTES, b' ');
	assert_eq!(hosted::read_change::<S>(&bytes).as_ref(), Ok(widest));
	bytes.push(b' ');
	assert_eq!(hosted::read_change::<S>(&bytes).err(), Some(Refused::Value));
}

/// Hold a copy to its kind's bounds against a host that sends anything.
///
/// Each change goes to the copy as a step of its own, with no room made for
/// it, and so does the copy's own state now and then. Each also goes with
/// its bytes damaged at places `seed` picks. The copy takes a send or
/// refuses it, and nothing it takes leaves it past its kind's check or
/// stops the process.
pub fn distrust<S: Live>(initial: S, changes: impl IntoIterator<Item = S::Change>, seed: u64) -> Tally {
	let mut dice = Dice::new(seed);
	let mut copy = retire(Copied::new(Snapshot {
		revision: 0,
		state: initial,
	}));
	let mut tally = Tally::default();
	for change in changes {
		let sent = if dice.one_in(16) {
			Sent::<S>::Snapshot(Snapshot {
				revision: copy.revision(),
				state: copy.state().clone(),
			})
		} else {
			Sent::Step(Step {
				revision: copy.revision() + 1,
				changes: vec![change],
			})
		};
		let references = sent.held().len();
		let Ok(bytes) = sent.encode() else {
			tally.refused += 1;
			continue;
		};
		for _ in 0..3 {
			let mut damaged = bytes.clone();
			damage(&mut damaged, &mut dice);
			offer(&mut copy, &damaged, references, &mut tally);
		}
		offer(&mut copy, &bytes, references, &mut tally);
	}
	tally
}

/// Change `bytes` in one place: another digit, another byte, a cut, or a
/// piece said twice. A digit for a digit leaves most sends readable.
fn damage(bytes: &mut Vec<u8>, dice: &mut Dice) {
	let at = dice.below(bytes.len());
	match dice.below(6) {
		0..=2 => {
			if let Some(digit) = (at..bytes.len()).find(|at| bytes[*at].is_ascii_digit()) {
				bytes[digit] = b'0' + dice.below(10) as u8;
			}
		}
		3 => bytes[at] = dice.roll() as u8,
		4 => bytes.truncate(at),
		_ => {
			let end = (at + dice.below(24)).min(bytes.len());
			let piece = bytes[at..end].to_vec();
			bytes.splice(at..at, piece);
		}
	}
}

/// Give `copy` the send `bytes` hold, as pages with `references` beside the
/// last.
fn offer<S: Live>(copy: &mut Copied<S>, bytes: &[u8], references: usize, tally: &mut Tally) {
	let Ok(received) = read::<S, ()>(bytes, &vec![(); references]) else {
		tally.refused += 1;
		return;
	};
	match copy.clone().take(received.sent) {
		Ok(next) => {
			if let Err(refusal) = next.state().check() {
				panic!("a copy took a send past its kind's bounds ({refusal:?})");
			}
			*copy = next;
			tally.accepted += 1;
		}
		Err(_) => tally.refused += 1,
	}
}

/// Send `sent` as its pages with a reference beside it for each number it
/// names, and read it back.
fn travel<S: Live>(sent: Sent<S>) -> Sent<S> {
	let bytes = match sent.encode() {
		Ok(bytes) => bytes,
		Err(invalid) => panic!("{invalid}: {} bytes allowed for {sent:?}", S::MAX_SENT_BYTES),
	};
	let received = match read::<S, _>(&bytes, &sent.held()) {
		Ok(received) => received,
		Err(invalid) => panic!("an honest send was refused ({invalid}): {sent:?}"),
	};
	assert_eq!(received.sent, sent, "a send read back as something else");
	let paired = |(number, reference): &(_, _)| number == reference;
	assert!(
		received.references.iter().all(paired),
		"a reference was paired with another's number"
	);
	received.sent
}

fn retire<S: Live>(copy: Result<Copied<S>, super::Retired<S::Refusal>>) -> Copied<S> {
	match copy {
		Ok(copy) => copy,
		Err(retired) => panic!("an honest source retired its own copy: {retired:?}"),
	}
}

/// A small deterministic generator for a kind's change sequences. The same
/// seed gives the same sequence on every target, so a failure names its seed.
#[derive(Clone, Debug)]
pub struct Dice(u64);

impl Dice {
	pub fn new(seed: u64) -> Self {
		// Zero is the one state this generator never leaves.
		Self((seed ^ 0x9e37_79b9_7f4a_7c15).max(1))
	}
	pub fn roll(&mut self) -> u64 {
		self.0 ^= self.0 << 13;
		self.0 ^= self.0 >> 7;
		self.0 ^= self.0 << 17;
		self.0
	}
	/// A number below `bound`, which is at least one.
	pub fn below(&mut self, bound: usize) -> usize {
		(self.roll() % bound.max(1) as u64) as usize
	}
	/// True once in `odds` rolls.
	pub fn one_in(&mut self, odds: usize) -> bool {
		self.below(odds) == 0
	}
}
