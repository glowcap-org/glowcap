//! The public names a pending write adds. They are claimed before the write
//! can yield, and only the writer releases them, once the outcome is known
//! and installed. A name the authority already holds needs no second claim.
use super::{Authority, State};
use rooms_application::{failure::FailureCode, server::rooms::RoomKey};
use std::{cell::RefCell, collections::BTreeMap, rc::Rc};

#[derive(Clone, Default)]
pub(super) struct Pending(Rc<RefCell<BTreeMap<String, RoomKey>>>);

impl Pending {
	pub fn claims(&self, name: &str, own: Option<&RoomKey>) -> bool {
		self.0
			.borrow()
			.get(&name.to_lowercase())
			.is_some_and(|key| Some(key) != own)
	}
	pub fn reserve(&self, state: &State, next: &Authority) -> Result<(), String> {
		let mut names = BTreeMap::new();
		for (name, id) in next.public_rooms() {
			if state.authority.holds_public_name(name, id) {
				continue;
			}
			let own = RoomKey::durable(id);
			if state.public_name_taken(name, Some(&own)) {
				return Err(FailureCode::RoomExists.line(format_args!("room \"{name}\" already exists")));
			}
			names.insert(name.to_lowercase(), own);
		}
		*self.0.borrow_mut() = names;
		Ok(())
	}
	pub fn release(&self) {
		self.0.borrow_mut().clear();
	}
}
