//! The private destination for one issued direct turn.
use super::{Owner, Table};
use glowcap::{Ref, Session};
use rooms_application::live::{
	hosting::{MAX_OPEN, ObjectId, ProcessId, Refusal},
	transcript,
};
use rooms_glowcap::client::{Deadline, Tasks};
use std::{collections::VecDeque, rc::Rc};

pub(in crate::session::managed) struct Front {
	pub(in crate::session::managed) object: ObjectId,
	pub(in crate::session::managed) source: Ref,
	pub(in crate::session::managed) inbox: Ref,
	process: ProcessId,
	over: Option<Session>,
}

impl Front {
	fn current<P: Tasks>(&self, table: &Table<P>) -> bool {
		table.is_open(self.object)
			&& table
				.opener(self.object)
				.is_some_and(|(process, held)| process == self.process && held.source == self.source)
			&& table.attached(self.process).is_some_and(|attached| {
				attached.inbox == self.inbox && !attached.inbox.released() && attached.is(self.over.as_ref())
			})
			&& self.over.as_ref().is_none_or(Session::is_open)
	}
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Binding {
	turn: [u8; 32],
	object: ObjectId,
	process: ProcessId,
}

struct Registration {
	binding: Binding,
	front: Rc<Front>,
}

/// A known owner can be gone. A token this owner never received or forgot
/// supplies no evidence about the outcome of an earlier request.
pub(in crate::session::managed) enum Lookup {
	Ready(Rc<Front>),
	Retired,
	Unknown,
}

#[derive(Default)]
pub(super) struct Fronts {
	active: Vec<Registration>,
	retired: VecDeque<Binding>,
}

impl Fronts {
	pub(super) fn clear(&mut self) {
		self.active.clear();
		self.retired.clear();
	}

	pub(super) fn prune<P: Tasks>(&mut self, table: &Table<P>) {
		let retired = &mut self.retired;
		self.active.retain(|registration| {
			if registration.front.current(table) {
				return true;
			}
			Self::remember(retired, registration.binding);
			false
		});
	}

	fn remember(retired: &mut VecDeque<Binding>, binding: Binding) {
		if retired.len() == MAX_OPEN {
			retired.pop_front();
		}
		retired.push_back(binding);
	}

	pub(super) fn retire(&mut self, process: ProcessId, object: ObjectId, turn: [u8; 32]) -> Result<(), String> {
		let binding = Binding { turn, object, process };
		if self.retired.contains(&binding) {
			return Ok(());
		}
		let at = self
			.active
			.iter()
			.position(|registration| registration.binding == binding)
			.ok_or("direct continuation registration is unavailable")?;
		self.active.swap_remove(at);
		Self::remember(&mut self.retired, binding);
		Ok(())
	}
}

impl<P: Tasks + Deadline + Clone + 'static> Owner<P> {
	pub(in crate::session::managed) fn direct_front(&self, turn: &[u8; 32]) -> Lookup {
		let fronts = self.fronts.borrow();
		match fronts
			.active
			.iter()
			.find(|registration| registration.binding.turn == *turn)
		{
			Some(registration) if registration.front.current(&self.table.borrow()) => {
				Lookup::Ready(registration.front.clone())
			}
			Some(_) => Lookup::Retired,
			None if fronts.retired.iter().any(|known| known.turn == *turn) => Lookup::Retired,
			None => Lookup::Unknown,
		}
	}

	pub(super) fn register_direct(
		&self,
		table: &Table<P>,
		process: ProcessId,
		object: ObjectId,
		turn: [u8; 32],
	) -> Result<(), String> {
		let (_, held) = table
			.opener(object)
			.filter(|(opener, _)| *opener == process)
			.filter(|_| table.kind(object) == Some(transcript::KIND) && table.is_open(object))
			.ok_or(Refusal::Object)?;
		let attached = table.attached(process).ok_or(Refusal::Process)?;
		let over = attached.over.as_ref().map(|(session, _)| session.borrowed());
		let exporter = self
			.host
			.reference_session(&attached.inbox)
			.map_err(|error| error.to_string())?;
		if !attached.is(exporter.as_ref()) {
			return Err("direct continuation inbox must belong to the attached process connection".into());
		}
		let front = Front {
			object,
			process,
			source: held.source.clone(),
			inbox: attached.inbox.clone(),
			over,
		};
		if !front.current(table) {
			return Err("direct continuation inbox is unavailable".into());
		}
		let binding = Binding { turn, process, object };
		let mut fronts = self.fronts.borrow_mut();
		fronts.prune(table);
		if let Some(known) = fronts.active.iter().find(|known| known.binding.turn == turn) {
			if known.binding == binding {
				return Ok(());
			}
			return Err("direct continuation turn already belongs to an object".into());
		}
		if fronts.retired.iter().any(|known| known.turn == turn) {
			return Err("direct continuation turn is retired".into());
		}
		if fronts.active.len() == MAX_OPEN || fronts.active.iter().any(|known| known.binding.object == object) {
			return Err("direct continuation registration has no room".into());
		}
		fronts.active.push(Registration {
			binding,
			front: Rc::new(front),
		});
		Ok(())
	}
}
