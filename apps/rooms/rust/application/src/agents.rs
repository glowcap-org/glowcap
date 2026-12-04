//! The live object kinds only agents use (ADR-0077). Every Rooms session
//! knows the kinds in `live::kind::KINDS`, and a session that serves agents
//! adds these to them, so nothing on the Rooms side names an agent.
use crate::live::kind::{KINDS, Kind};

pub mod bot;
pub mod thread;

/// Every kind a session that serves agents hosts and follows.
pub fn kinds() -> impl Iterator<Item = Kind> {
	KINDS
		.into_iter()
		.chain([Kind::of::<thread::Thread>(), Kind::of::<bot::Bot>()])
}
