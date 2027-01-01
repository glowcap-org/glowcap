use super::state::{Seat, Shared};
use glowcap::Argument;
use rooms_application::{
	directory::{self, Shape, wire},
	protocol_data,
	room::ArgumentView,
	server::irc::room::Asked,
};
use rooms_glowcap::{Arguments, Value};
type Reply = Result<Argument, String>;

fn data(args: &[Argument]) -> Result<(), String> {
	if args.iter().any(|arg| Value(arg).contains_capability()) {
		Err("this IRC bridge method takes only data".into())
	} else {
		Ok(())
	}
}
fn empty(verb: &str, args: &[Argument]) -> Result<(), String> {
	if args.is_empty() {
		Ok(())
	} else {
		Err(format!("{verb} takes no arguments"))
	}
}
pub(super) fn directory(shared: Shared) -> impl FnMut(Option<&str>, &[Argument]) -> Reply {
	move |verb, args| {
		let verb = verb.ok_or("direct invocation is not supported")?;
		let mut state = shared.borrow_mut();
		let (id, session) = state.caller()?;
		if !matches!(verb, protocol_data::WATCH | directory::WATCH) {
			data(args)?;
		}
		let rich = matches!(verb, directory::LIST | directory::WATCH);
		let shape = if rich { Shape::Publication } else { Shape::Baseline };
		match verb {
			protocol_data::LIST => {
				empty(verb, args)?;
				Ok(wire::rooms::<Arguments>(&[state.room.info()], shape))
			}
			directory::LIST => {
				let after = match args {
					[] => None,
					[Argument::String(cursor)] => Some(
						directory::Cursor::parse(cursor)
							.ok_or("listPublications takes nothing or a page cursor it answered")?,
					),
					_ => return Err("listPublications takes nothing or a page cursor it answered".into()),
				};
				// The bridge lists one channel, held under its publication id.
				let row = state.room.info();
				let key = state.room.publication_id().to_owned();
				let walk = after
					.is_none_or(|cursor| cursor.precedes(row.kind, &key))
					.then_some((key, row));
				Ok(wire::page::<Arguments>(&directory::Page::cut(walk)))
			}
			directory::NAMED => {
				let [Argument::String(name)] = args else {
					return Err("namedPublications takes one public room name".into());
				};
				let row = state.room.info();
				let rows: Vec<_> = row
					.name
					.text()
					.as_str()
					.is_some_and(|listed| listed.to_lowercase() == name.to_lowercase())
					.then_some(row)
					.into_iter()
					.collect();
				Ok(wire::rooms::<Arguments>(&rows, Shape::Publication))
			}
			protocol_data::WATCH | directory::WATCH => {
				let [Argument::Reference(inbox)] = args else {
					return Err("watch needs one inbox capability".into());
				};
				let row = state.room.info();
				let (snapshot, replaced) = state
					.directory
					.watch(id, inbox.clone(), shape, [row].into_iter())
					.map_err(|e| e.reason())?;
				if let Some(old) = replaced {
					state.release(old.connection, old.capability);
				}
				Ok(wire::snapshot::<Arguments>(&snapshot, shape))
			}
			protocol_data::ENTER | directory::creation::ENTER_PUBLICATION => {
				let expected = if verb == protocol_data::ENTER {
					state.room.name()
				} else {
					state.room.publication_id()
				};
				if args.len() != 1 || args[0].as_str() != Some(expected) {
					return Err("no-such-room: that IRC room publication is not current".into());
				}
				session
					.spawn(room(shared.clone()))
					.map(Argument::Reference)
					.map_err(|e| e.to_string())
			}
			protocol_data::OPEN => Err("an IRC bridge lists channels; it cannot create one".into()),
			_ => Err(format!("IRC bridge directory has no method {verb}")),
		}
	}
}
fn room(shared: Shared) -> impl FnMut(Option<&str>, &[Argument]) -> Reply {
	move |verb, args| {
		let verb = verb.ok_or("direct invocation is not supported")?;
		let mut state = shared.borrow_mut();
		let (id, session) = state.caller()?;
		if verb != protocol_data::SUBSCRIBE {
			data(args)?;
			empty(verb, args)?;
		}
		match verb {
			protocol_data::CALLED => Ok(state.room.name().into()),
			protocol_data::PRIVATE => Ok("listed".into()),
			protocol_data::MANAGED_ROOM_IDENTITY => Ok(state.room.publication_id().into()),
			protocol_data::MEMBERSHIP_KIND => Ok(state.seat_kind().as_str().into()),
			protocol_data::ROOM_POLICY => Ok(Argument::List(
				rooms_application::room::policy::RoomPolicy::Open
					.modes()
					.map(Argument::from)
					.into(),
			)),
			protocol_data::SUBSCRIBE => {
				let [Argument::String(nick), Argument::Reference(inbox)] = args else {
					return Err("subscribe needs one name and inbox capability".into());
				};
				state.room.admit_reader(id, nick).map_err(|e| e.reason())?;
				let generation = state
					.generation
					.checked_add(1)
					.ok_or("bridge membership generations exhausted")?;
				let seat = session
					.spawn(membership(shared.clone(), id, generation))
					.map_err(|e| e.to_string())?;
				let kind = state.seat_kind();
				let note = if !state.writable {
					format!("IRC messages from {} are read-only here", state.room.channel())
				} else if nick.is_empty() {
					format!(
						"messages from members with a name are relayed to {}",
						state.room.channel()
					)
				} else {
					format!("messages are relayed to {} as <{nick}>", state.room.channel())
				};
				let line_bytes = state.room.line_bytes();
				let effects = state
					.room
					.subscribe(id, nick, inbox.clone(), kind, &note, line_bytes, &|_| None)
					.map_err(|e| e.reason())?;
				state.generation = generation;
				if let Some(old) = state.seats.insert(
					id,
					Seat {
						generation,
						capability: seat.clone(),
					},
				) {
					state.release(id, old.capability);
				}
				state.apply(effects);
				// No subject facet and no files facet: IRC has no way to
				// carry bytes, and a client that holds nothing draws no control.
				Ok(Argument::List(vec![
					Argument::Reference(seat),
					kind.as_str().into(),
					Argument::Void,
					Argument::Void,
					state.room.publication_id().into(),
				]))
			}
			_ => Err(format!("IRC bridge room has no method {verb}")),
		}
	}
}
fn membership(shared: Shared, id: u64, generation: u64) -> impl FnMut(Option<&str>, &[Argument]) -> Reply {
	move |verb, args| {
		let verb = verb.ok_or("direct invocation is not supported")?;
		data(args)?;
		let mut state = shared.borrow_mut();
		let (_, session) = state.caller()?;
		if state.seats.get(&id).is_none_or(|seat| seat.generation != generation) {
			// The seat that replaced this one stays, as an ordinary room's does.
			if rooms_application::room::membership::ends_seat(verb) {
				empty(verb, args)?;
				return Ok(Argument::Void);
			}
			return Err("not-room-member: this IRC bridge membership has ended".into());
		}
		if let Some(shape) = Asked::shape(verb) {
			if !state.writable {
				return Err("this IRC bridge is read-only; posting outward has not been granted".into());
			}
			let values: Vec<_> = args.iter().map(Value).collect();
			let asked = Asked::read(shape, &values).map_err(|e| e.reason())?;
			if let Some(effects) = state.room.repeated(id, asked).map_err(|e| e.reason())? {
				state.apply(effects);
				return Ok(Argument::Void);
			}
			let post = state.room.prepare_post(id, asked).map_err(|e| e.reason())?;
			let line = post.line;
			let sent = state.posts.post(&session, post, state.room.channel());
			match sent {
				Ok(_) => state.demand(),
				Err(_) => state.room.abandon_post(line),
			}
			return sent;
		}
		match verb {
			rooms_application::protocol_data::MEMBERSHIP_KIND => {
				empty(verb, args)?;
				Ok(state.seat_kind().as_str().into())
			}
			protocol_data::LEAVE | protocol_data::STEP_OUT => {
				empty(verb, args)?;
				state.retire(id);
				Ok(Argument::Void)
			}
			protocol_data::AWAY => {
				let [Argument::String(why)] = args else {
					return Err("away needs one reason".into());
				};
				let effects = state.room.away(id, why).map_err(|e| e.reason())?;
				state.apply(effects);
				Ok(Argument::Void)
			}
			_ => Err(format!("IRC bridge membership has no method {verb}")),
		}
	}
}
