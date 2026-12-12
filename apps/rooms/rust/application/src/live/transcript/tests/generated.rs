//! The transcript kind's laws under generated changes.
use super::*;
use crate::room::line_ref::LineRef;

/// Makes changes for the laws: mostly ones a transcript accepts, and enough
/// it refuses to prove a refusal leaves no mark.
struct Maker {
	dice: Dice,
	next: u32,
	/// Bodies large enough to reach the transcript's byte bound.
	heavy: bool,
}

impl Maker {
	fn id(&mut self) -> EntryId {
		if self.next == 0 || self.dice.one_in(40) {
			return EntryId(self.next + 50);
		}
		let reach = if self.dice.one_in(5) {
			self.next
		} else {
			self.next.min(6)
		};
		EntryId(self.next - 1 - self.dice.below(reach as usize) as u32)
	}
	fn text(&mut self) -> String {
		let most = if self.heavy { 12_000 } else { 24 };
		"t".repeat(self.dice.below(most))
	}
	fn line(&mut self) -> String {
		match self.dice.below(30) {
			0 => "two\nlines".into(),
			1 => "t".repeat(MAX_TITLE_BYTES + 1),
			n => "t".repeat(n),
		}
	}
	fn control(&mut self) -> Option<Control> {
		match self.dice.below(3) {
			0 => None,
			1 => control("steer", self.dice.below(99) as u32),
			_ => control("operate", 100 + self.dice.below(99) as u32),
		}
	}
	fn status(&mut self) -> Status {
		[
			Status::Pending,
			Status::Active,
			Status::Active,
			Status::Done,
			Status::Failed,
			Status::Declined,
		][self.dice.below(6)]
	}
	fn answer(&mut self) -> Answer {
		Answer {
			choice: (!self.dice.one_in(4)).then(|| self.dice.below(3) as u8),
			text: if self.dice.one_in(3) {
				self.line()
			} else {
				String::new()
			},
		}
	}
	fn body(&mut self) -> Body {
		match self.dice.below(9) {
			0 => Body::Diff {
				path: self.line(),
				patch: self.text(),
			},
			1 => Body::List(
				(0..self.dice.below(5))
					.map(|_| Item {
						text: self.line(),
						state: [ItemState::Pending, ItemState::Active, ItemState::Done][self.dice.below(3)],
					})
					.collect(),
			),
			2 | 3 => Body::Request(Request {
				prompt: self.text(),
				choices: (0..self.dice.below(4)).map(|n| alloc::format!("choice {n}")).collect(),
				free_text: self.dice.one_in(2),
				answer: if self.dice.one_in(12) {
					Some(self.answer())
				} else {
					None
				},
				control: self.control(),
			}),
			4 => Body::Child(Linked {
				kind: word("transcript"),
				reference: Held(200 + self.dice.below(99) as u32),
			}),
			5 => Body::Data(self.text()),
			6 => Body::Exchange {
				input: self.line(),
				output: self.text(),
			},
			_ => Body::Text(self.text()),
		}
	}
	fn open(&mut self) -> Change {
		let id = if self.dice.one_in(25) {
			self.id()
		} else {
			EntryId(self.next)
		};
		self.next = self.next.max(id.0 + 1);
		let status = if self.dice.one_in(6) {
			self.status()
		} else {
			Status::Active
		};
		let content = match self.dice.below(20) {
			0 => Content::Trimmed,
			1 => Content::Withheld,
			_ => Content::Body(self.body()),
		};
		// A person's entry usually names the line they said, and a producer's
		// now and then does, which the transcript refuses. The entry's own
		// identity decides, so the dice give the same changes as before.
		let voice = Voice::ALL[self.dice.below(2)];
		let names = if voice == Voice::Person {
			id.0 % 4 != 3
		} else {
			id.0 % 40 == 39
		};
		let said = names
			.then(|| LineRef::new(u64::from(id.0) + 1, "ann", 1_000).ok())
			.flatten();
		Change::Open(Box::new(Entry {
			id,
			label: word(["said", "thought", "run", "question", "novel"][self.dice.below(5)]),
			voice,
			said,
			title: self.line(),
			status,
			outlined: self.dice.one_in(3),
			began: self.dice.roll() & MAX_MOMENT,
			ended: (status.settled() != self.dice.one_in(30)).then_some(7),
			content,
		}))
	}
	fn change(&mut self) -> Change {
		let id = self.id();
		match self.dice.below(100) {
			0..25 => self.open(),
			25..55 => Change::Append { id, text: self.text() },
			55..63 => Change::Rewrite { id, body: self.body() },
			63..68 => Change::Retitle { id, title: self.line() },
			68..80 => Change::Move {
				id,
				status: self.status(),
				at: self.dice.roll() & MAX_MOMENT,
			},
			80..90 => Change::Settle {
				id,
				answer: self.answer(),
				status: self.status(),
				at: self.dice.roll() & MAX_MOMENT,
			},
			90..93 => Change::Trim { id },
			93..95 => Change::Forget { id },
			95..96 => Change::Title(self.line()),
			96..97 => Change::Within(Some(Linked {
				kind: word("terminal"),
				reference: Held(300 + self.dice.below(99) as u32),
			})),
			97..99 => Change::Stop(self.control()),
			_ => Change::Progress(match self.dice.below(60) {
				0 => Progress::Closed(Ending::Stopped),
				1 => Progress::Idle,
				n if n % 2 == 0 => Progress::Waiting,
				_ => Progress::Working,
			}),
		}
	}
}

fn changes(seed: u64, count: usize, heavy: bool) -> Vec<Change> {
	let mut maker = Maker {
		dice: Dice::new(seed),
		next: 0,
		heavy,
	};
	(0..count).map(|_| maker.change()).collect()
}

#[test]
fn the_laws_hold_for_every_share_and_depth() {
	let follows = laws::follows(&[&[][..], &["steer"], &["steer", "operate"]].map(controls));
	let runs = (0..48).map(|seed| laws::hold(Tx::new(head()).unwrap(), &follows, changes(seed, 400, false)));
	let total: laws::Tally = runs.sum();
	assert!(total.accepted > 6_000 && total.refused > 2_000, "{total:?}");
}

#[test]
fn the_laws_hold_at_the_transcript_bounds() {
	let follows = [
		follow(Detail::Outline, &[], Depth::Brief),
		follow(Detail::Outline, &["steer"], Depth::Whole),
		follow(Detail::Full, &["steer", "operate"], Depth::Whole),
	];
	let mut room = 0;
	for seed in 0..3 {
		let tally = laws::hold(Tx::new(head()).unwrap(), &follows, changes(seed, 1_600, true));
		assert!(tally.accepted > 400, "seed {seed}: {tally:?}");
		room += tally.room;
	}
	assert!(room > 50, "the generated changes never filled a transcript: {room}");
}

#[test]
fn a_copy_keeps_its_bounds_whatever_its_host_sends() {
	let runs = (0..6).map(|seed| laws::distrust(Tx::new(head()).unwrap(), changes(seed, 300, seed % 2 == 0), seed));
	let total: laws::Tally = runs.sum();
	assert!(total.accepted > 600 && total.refused > 600, "{total:?}");
}
