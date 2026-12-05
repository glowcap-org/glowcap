//! The bot kind's rules and its laws under generated changes.
use super::*;
use crate::live::{
	fixtures::{self, controls},
	laws::{self, Dice},
};
use alloc::vec::Vec;

fn bot() -> Bot {
	Bot::new("scout".into()).unwrap()
}
fn turn(reference: u32) -> Linked {
	Linked {
		kind: fixtures::word(transcript::KIND),
		reference: Held(reference),
	}
}

#[test]
fn a_bot_lists_its_open_turns_oldest_first_until_each_closes() {
	let mut bot = bot();
	for reference in [4, 2, 9] {
		bot.apply(Change::Turn(turn(reference))).unwrap();
	}
	bot.apply(Change::Done(Held(2))).unwrap();
	let listed: Vec<u32> = bot.turns().iter().map(|turn| turn.reference.0).collect();
	assert_eq!(listed, [4, 9]);
	let mut numbers = Numbers::default();
	bot.held(&mut numbers);
	assert_eq!(numbers.linked, [Held(4), Held(9)]);
	let terminal = Linked {
		kind: fixtures::word("terminal"),
		..turn(20)
	};
	for (change, refusal) in [
		(Change::Turn(turn(4)), Refusal::Turn),
		(Change::Turn(terminal), Refusal::Turn),
		(Change::Done(Held(2)), Refusal::Done),
		(Change::End(Status::Open), Refusal::Open),
	] {
		assert_eq!(bot.clone().apply(change.clone()), Err(refusal), "{change:?}");
	}
	bot.apply(Change::End(Status::Closed)).unwrap();
	assert!(bot.turns().is_empty(), "an ended bot lists nothing");
	assert_eq!(bot.apply(Change::Turn(turn(30))), Err(Refusal::Ended));
}

#[test]
fn a_bot_never_lets_an_open_turn_go_to_list_another() {
	let mut bot = bot();
	for reference in 0..MAX_TURNS as u32 {
		bot.apply(Change::Turn(turn(reference))).unwrap();
	}
	assert_eq!(bot.fit(&Change::Turn(turn(100))), Err(Refusal::Size));
	assert_eq!(bot.turns().len(), MAX_TURNS);
}

#[test]
fn a_bot_is_named_by_one_line() {
	for name in ["", " ", "two\nlines"] {
		assert!(Bot::new(name.into()).is_err(), "{name:?}");
	}
}

/// Turns opening and closing, with a refused change now and then.
fn changes(seed: u64, count: usize) -> Vec<Change> {
	let mut dice = Dice::new(seed);
	let mut out = Vec::with_capacity(count);
	for _ in 0..count {
		let reference = dice.below(24) as u32;
		let change = match dice.below(10) {
			0..=4 => Change::Turn(turn(reference)),
			5..=8 => Change::Done(Held(reference)),
			_ if dice.one_in(20) => Change::End(Status::Closed),
			_ => Change::End(Status::Open),
		};
		out.push(change);
	}
	out
}

#[test]
fn the_laws_hold_for_every_share_and_depth() {
	let follows = laws::follows(&[&[][..], &["steer"], &["steer", "operate"]].map(controls));
	let runs = (0..48).map(|seed| laws::hold(bot(), &follows, changes(seed, 200)));
	let total: laws::Tally = runs.sum();
	assert!(total.accepted > 1_000 && total.refused > 200, "{total:?}");
}

#[test]
fn a_copy_keeps_its_bounds_whatever_its_host_sends() {
	let runs = (0..6).map(|seed| laws::distrust(bot(), changes(seed, 200), seed));
	let total: laws::Tally = runs.sum();
	assert!(total.accepted > 100 && total.refused > 100, "{total:?}");
}

#[test]
fn the_widest_change_fits_its_bound() {
	let widest = Change::Turn(turn(u32::MAX));
	bot().apply(widest.clone()).unwrap();
	laws::change_bound::<Bot>(&widest);
}
