//! Classify a callback once, before the sender can occupy a queue slot.
//! Only the methods of the installed actor can cross into its worker.
use super::Pending;
use glowcap::Argument;
use rooms_application::{direct, protocol_data as protocol};
use rooms_glowcap::client::direct::continuation::{self, Verb};

#[derive(Clone, Copy)]
pub(super) enum Kind {
	Notification,
	Directory,
	Direct,
	Line,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Method {
	Event(&'static str),
	ReadThread,
	Offer,
	Retire,
	Decision(Verb),
}

impl Kind {
	pub(super) fn method(self, name: &str, args: &[Argument]) -> Result<&'static Method, String> {
		use Method::*;
		Ok(match (self, name) {
			(Self::Notification | Self::Directory, protocol::NOTIFY) => &Event(protocol::NOTIFY),
			(Self::Line, protocol::EDIT) => &Event(protocol::EDIT),
			(Self::Line, protocol::REFILE) => &Event(protocol::REFILE),
			(Self::Line, protocol::WITHDRAW) => &Event(protocol::WITHDRAW),
			(Self::Direct, direct::DM) => &Event(direct::DM),
			(Self::Direct, direct::READY) => &Event(direct::READY),
			(Self::Direct, direct::TYPING) => &Event(direct::TYPING),
			(Self::Direct, direct::HAND_ROOM) => &Event(direct::HAND_ROOM),
			(Self::Direct, direct::OFFER_ROOM) => &Event(direct::OFFER_ROOM),
			(Self::Direct, direct::HAND_ARCHIVE) => &Event(direct::HAND_ARCHIVE),
			(Self::Direct, direct::OFFER_ARCHIVE) => &Event(direct::OFFER_ARCHIVE),
			(Self::Direct, direct::standing::READ) if args.is_empty() => &ReadThread,
			(Self::Direct, continuation::OFFER) => &Offer,
			(Self::Direct, continuation::RETIRE) => &Retire,
			(Self::Direct, continuation::REDEEM) => &Decision(Verb::Redeem),
			(Self::Direct, continuation::VERIFY) => &Decision(Verb::Verify),
			(Self::Direct, _) => return Err("Unknown direct inbox method".into()),
			(Self::Line, _) => return Err("Unknown direct line method".into()),
			_ => return Err("Session inbox accepts only notify".into()),
		})
	}
}

impl Method {
	pub(super) fn name(&self) -> &'static str {
		match self {
			Self::Event(name) => name,
			Self::ReadThread => direct::standing::READ,
			Self::Offer => continuation::OFFER,
			Self::Retire => continuation::RETIRE,
			Self::Decision(verb) => verb.as_str(),
		}
	}

	pub(super) fn check_wire(&self, args: &[Argument], bytes: usize) -> Result<(), String> {
		use continuation::{
			OFFER_ARG_COUNT, OFFER_MATERIAL_BYTES, REDEMPTION_ARG_COUNT, REDEMPTION_MATERIAL_BYTES, RETIRE_ARG_COUNT,
			RETIRE_MATERIAL_BYTES,
		};
		let (count, material) = match self {
			Self::Offer => (OFFER_ARG_COUNT, OFFER_MATERIAL_BYTES),
			Self::Retire => (RETIRE_ARG_COUNT, RETIRE_MATERIAL_BYTES),
			Self::Decision(_) => (REDEMPTION_ARG_COUNT, REDEMPTION_MATERIAL_BYTES),
			_ => return Ok(()),
		};
		if args.len() != count || bytes > size_of::<Pending>() + count * size_of::<Argument>() + material {
			return Err("direct continuation exceeds its wire bound".into());
		}
		Ok(())
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn methods_stay_on_their_installed_actor() {
		let methods = [
			(Kind::Direct, direct::DM),
			(Kind::Direct, direct::standing::READ),
			(Kind::Direct, continuation::REDEEM),
			(Kind::Direct, continuation::VERIFY),
			(Kind::Direct, continuation::OFFER),
			(Kind::Direct, continuation::RETIRE),
			(Kind::Line, protocol::EDIT),
			(Kind::Line, protocol::REFILE),
			(Kind::Line, protocol::WITHDRAW),
			(Kind::Notification, protocol::NOTIFY),
		];
		for (owner, name) in methods {
			assert_eq!(owner.method(name, &[]).unwrap().name(), name);
			assert_eq!(Kind::Direct.method(name, &[]).is_ok(), matches!(owner, Kind::Direct));
			assert_eq!(Kind::Line.method(name, &[]).is_ok(), matches!(owner, Kind::Line));
			for kind in [Kind::Directory, Kind::Notification] {
				assert_eq!(kind.method(name, &[]).is_ok(), name == protocol::NOTIFY);
			}
		}
		assert!(Kind::Direct.method(direct::standing::READ, &[Argument::Void]).is_err());
	}
}
