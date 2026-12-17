//! One post to a seat or to a files facet. A rejected retained post
//! completes through the same membership inbox as an accepted one,
//! independently of the future observing line authority.
use super::{
	history, lines, seat,
	state::{Shared, State},
};
use glowcap::{Argument, Ref, Session};
use rooms_application::{
	room::{ArgumentView, carries::Carried, correlation, post, receipt},
	server::rooms::{Delivery, LineKey, MembershipKey, Mutation, Refusal, RoomKey, Rooms},
};
use rooms_glowcap::Value;
use std::{cell::Cell, rc::Rc};

/// The caller, the place, and the arguments of one post.
pub(super) struct Post<'a> {
	pub shared: &'a Shared,
	pub room: &'a RoomKey,
	pub membership: MembershipKey,
	pub session: &'a Session,
	pub connection: u64,
	pub args: &'a [Argument],
	pub shape: post::Shape,
}

impl<'a> Post<'a> {
	/// The connection and operation a correlated post answers. Every other
	/// shape answers none.
	fn correlation(&self, state: &State) -> Result<Option<(u64, &'a str)>, String> {
		if self.shape != post::Shape::Correlated {
			return Ok(None);
		}
		let caller = state
			.connection_of(self.session)
			.ok_or("post needs a live calling connection")?;
		let operation = self
			.shape
			.named(self.args)
			.and_then(Argument::as_str)
			.filter(|operation| correlation::valid(operation))
			.ok_or("post needs its bounded operation identity")?;
		Ok(Some((caller, operation)))
	}

	/// The receipt a receipted post is answered through.
	fn delivery(&self, state: &State) -> Result<Option<Delivery<u64>>, String> {
		if self.shape != post::Shape::Receipted {
			return Ok(None);
		}
		Ok(Some(Delivery {
			caller: state
				.connection_of(self.session)
				.ok_or("post needs a live calling connection")?,
			request: self
				.shape
				.named(self.args)
				.and_then(|arg| Value(arg).integer())
				.and_then(receipt::request)
				.ok_or("post needs a bounded receipt request")?,
		}))
	}

	/// Say the line. `fields` words the refusal of arguments the verb does
	/// not take, and `say` makes the room's change from the text and what
	/// the line carries. A receipted post that is refused is answered
	/// through its receipt as well.
	pub(super) fn say(
		&self,
		state: &mut State,
		fields: impl Fn() -> String,
		say: impl FnOnce(&mut Rooms<u64, Ref>, &str, Carried, Option<Delivery<u64>>) -> Said,
	) -> Result<Argument, String> {
		let correlation = self.correlation(state)?;
		let delivery = self.delivery(state)?;
		let result = self.apply(state, delivery, correlation, fields, say);
		if result.is_err()
			&& let Some(delivery) = delivery
		{
			state.apply_rooms(state.rooms.reject_delivery(self.room, self.membership, delivery));
		}
		result
	}

	fn apply(
		&self,
		state: &mut State,
		delivery: Option<Delivery<u64>>,
		correlation: Option<(u64, &str)>,
		fields: impl Fn() -> String,
		say: impl FnOnce(&mut Rooms<u64, Ref>, &str, Carried, Option<Delivery<u64>>) -> Said,
	) -> Result<Argument, String> {
		state.ingress(self.connection)?;
		let text = self.args.first().and_then(Argument::as_str).ok_or_else(&fields)?;
		let rest = self.args[1..].iter().map(Value);
		let carried = post::read(self.shape, text, rest).map_err(|error| match error {
			post::Invalid::Fields => fields(),
			error => error.into(),
		})?;
		let key = Rc::new(Cell::new(None));
		state
			.rooms
			.require_participant(self.room, self.membership)
			.map_err(seat::refusal)?;
		// A name the room already answered for makes no second line. The
		// first line's capability and notification are the answer again.
		if let Some((caller, operation)) = correlation
			&& let Some(repeated) = state
				.rooms
				.repeated(self.room, self.membership, caller, operation, text)
		{
			let (line, effects) =
				repeated.map_err(|_| "this operation already named a message with other words".to_string())?;
			key.set(Some(line));
			let actor = self
				.session
				.spawn_owned(lines::line(self.shared.clone(), key))
				.map_err(|e| e.to_string())?;
			state.apply_rooms(effects);
			return lines::posted_reply(state, line, actor);
		}
		let act_bytes = carried
			.act
			.as_ref()
			.map_or(0, rooms_application::room::act::Act::retained_bytes);
		state.admit_message(self.connection, text.len() + carried.links.bytes() + act_bytes)?;
		let actor = self
			.session
			.spawn_owned(lines::line(self.shared.clone(), key.clone()))
			.map_err(|e| e.to_string())?;
		let line = history::mutate(state, |rooms| {
			let (line, mut mutation) = say(rooms, text, carried, delivery)?;
			if let Some((caller, operation)) = correlation {
				rooms.correlate(self.room, self.membership, caller, operation, line, &mut mutation);
			}
			Ok((line, mutation))
		})?;
		key.set(Some(line));
		lines::posted_reply(state, line, actor)
	}
}

/// The line a post made and the change that says it.
type Said = Result<(LineKey, Mutation<u64, Ref>), Refusal>;
