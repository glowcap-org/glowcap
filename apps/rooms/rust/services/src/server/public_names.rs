//! Whether a public name is free. One name reaches one room, whether it is
//! hosted here, forwarded from another server, or bridged from IRC, so every
//! verb that gives a room a name asks here.
use super::state::State;
use rooms_application::server::rooms::RoomKey;

impl State {
	/// Whether a room other than `own` has the public `name`, or may still
	/// return to it.
	pub fn public_name_taken(&self, name: &str, own: Option<&RoomKey>) -> bool {
		self.irc.holds_name(name) || self.unbridged_name_taken(name, own)
	}
	/// `public_name_taken` for the IRC gateway, which checks its own bridges
	/// while it is borrowed to add one.
	pub fn unbridged_name_taken(&self, name: &str, own: Option<&RoomKey>) -> bool {
		self.rooms.listed_name_taken(name, own, &self.authority)
			|| self.foreign.holds_name(name)
			|| self.authority_writer.claims_name(name, own)
	}
}
