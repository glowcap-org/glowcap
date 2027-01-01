//! A member with no name watches: it hears the room and is counted, and only
//! a named member is listed or may speak.
use super::*;

#[derive(Clone, Copy, Debug)]
enum Act {
	Watch,
	Join,
	Leave,
}

/// What one member has been told of who is here.
#[derive(Default)]
struct Told {
	names: Vec<String>,
	watching: usize,
}

/// Every order in which three connections watch, join and leave a room.
#[test]
fn every_member_knows_the_names_and_how_many_watch_whatever_the_order() {
	const NAMES: [&str; 3] = ["Alice", "Bob", "Carol"];
	const LENGTH: u32 = 5;
	let acts = [Act::Watch, Act::Join, Act::Leave];
	let choices = NAMES.len() * acts.len();
	for run in 0..choices.pow(LENGTH) {
		let mut world = World::new(false);
		let entrance = world.open(9, "Garden", RoomPolicy::Open);
		// Someone who stays keeps the room open.
		let mut seats = [None, None, None, Some(world.join(9, &entrance, "Host").membership)];
		let mut told: [Told; 4] = Default::default();
		told[3].names.push("Host".into());
		let mut named = [false, false, false, true];
		for step in 0..LENGTH {
			let choice = run / choices.pow(step) % choices;
			let (who, act) = (choice / acts.len(), acts[choice % acts.len()]);
			let connection = who as u32;
			let effects = match act {
				Act::Leave => {
					let Some(seat) = seats[who].take() else { continue };
					named[who] = false;
					world.rooms.retire_membership(&entrance.room, seat)
				}
				Act::Watch | Act::Join => {
					named[who] = matches!(act, Act::Join);
					let seated = world.join(connection, &entrance, if named[who] { NAMES[who] } else { "" });
					seats[who] = Some(seated.membership);
					seated.effects
				}
			};
			for (at, told) in told.iter_mut().enumerate().filter(|(at, _)| seats[*at].is_some()) {
				for notice in notices(&effects, if at == 3 { 9 } else { at as u32 }) {
					match notice {
						Notice::Roster(names) => told.names = names.to_vec(),
						Notice::Join { nick, .. } if !told.names.contains(nick) => told.names.push(nick.clone()),
						Notice::Leave { nick, .. } => told.names.retain(|name| name != nick),
						Notice::Watching(count) => told.watching = *count,
						_ => {}
					}
				}
			}
			let watching = (0..3).filter(|at| seats[*at].is_some() && !named[*at]).count();
			for (at, seat) in seats.iter().enumerate() {
				let Some(seat) = seat else { continue };
				let mut names = told[at].names.clone();
				names.sort();
				let mut here: Vec<_> = (0..4)
					.filter(|at| named[*at])
					.map(|at| if at == 3 { "Host" } else { NAMES[at] })
					.collect();
				here.sort_unstable();
				assert_eq!(names, here, "run {run}, step {step}: the names member {at} was told");
				assert_eq!(
					told[at].watching, watching,
					"run {run}, step {step}: the count member {at} was told"
				);
				assert_eq!(world.rooms.require_speaker(&entrance.room, *seat).is_ok(), named[at]);
			}
			assert_eq!(
				world.rooms.member_count(&entrance.room),
				seats.iter().flatten().count(),
				"a watcher takes a place"
			);
		}
	}
}

/// A session that gives up or takes a name joins again over the seat it has,
/// so a room it is alone in never empties.
#[test]
fn the_only_member_changes_between_watching_and_joining_without_closing_the_room() {
	let mut world = World::new(false);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let mut before = world.join(1, &entrance, "Alice").membership;
	for nick in ["", "Alice", "", "Bob"] {
		let seat = world.join(1, &entrance, nick).membership;
		// The session lets the replaced seat go once the new one is ready.
		let _ = world.rooms.retire_membership(&entrance.room, before);
		assert_eq!(world.rooms.member_count(&entrance.room), 1);
		assert_eq!(
			world.rooms.require_speaker(&entrance.room, seat).is_ok(),
			!nick.is_empty()
		);
		before = seat;
	}
}

#[test]
fn a_watcher_who_speaks_is_asked_for_a_name() {
	let mut world = World::new(false);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let watcher = world.join(1, &entrance, "").membership;
	let refused = world.rooms.require_speaker(&entrance.room, watcher).unwrap_err();
	assert_eq!(refused.code, Some(FailureCode::NickNeeded));
	let refused = world
		.rooms
		.away(&entrance.room, watcher, "lunch")
		.map(|_| ())
		.unwrap_err();
	assert_eq!(refused.code, Some(FailureCode::NickNeeded));
}
