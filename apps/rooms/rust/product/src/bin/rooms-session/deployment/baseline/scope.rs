//! A scope selects work. Prerequisites are inspected separately, and a
//! host must explicitly request the entire deployment to stop a member.
use super::{Result, SHARED, Step};

pub enum Scope {
	All,
	One(Step),
	Rooms,
	Bots,
	Access,
	Memberships,
}

impl Scope {
	pub const SECTIONS: [(&str, Self); 4] = [
		("rooms", Self::Rooms),
		("bots", Self::Bots),
		("access", Self::Access),
		("memberships", Self::Memberships),
	];

	pub fn parse(node: &str) -> Result<Self> {
		if let Some((_, scope)) = Self::SECTIONS.into_iter().find(|(name, _)| *name == node) {
			return Ok(scope);
		}
		let pair = |path: &str| {
			path.split_once('/')
				.map(|(a, b)| (a.into(), b.into()))
				.ok_or("unknown deployment resource")
		};
		Ok(Self::One(match node.split_once('/') {
			None if node == "owner" => Step::Owner,
			Some(("room", name)) => Step::Room(name.into()),
			Some(("bot", name)) => Step::Agent(name.into()),
			Some(("session", name)) => Step::Session(name.into()),
			Some(("seat", path)) => {
				let (member, room) = pair(path)?;
				Step::Seat(member, room)
			}
			Some(("control", path)) => {
				let (bot, session) = pair(path)?;
				Step::Control(bot, session)
			}
			Some(("operation", path)) => {
				let (session, capability) = pair(path)?;
				Step::Operation(session, capability)
			}
			_ => return Err("unknown deployment resource".into()),
		}))
	}

	pub fn includes(&self, step: &Step) -> bool {
		match self {
			Self::All => true,
			Self::Rooms => matches!(step, Step::Room(_)),
			Self::Bots => step.bot().is_some(),
			Self::Access => matches!(step, Step::Operation(..) | Step::Control(..)),
			Self::Memberships => matches!(step, Step::Seat(..)),
			Self::One(Step::Agent(name)) => step.bot() == Some(name),
			Self::One(key) => key == step,
		}
	}

	pub fn host_allows(&self, step: &Step) -> bool {
		!matches!(step, Step::Remove(_)) && self.includes(step)
			|| match self {
				Self::Rooms | Self::One(Step::Room(_)) => matches!(step, Step::Owner),
				Self::Bots | Self::One(Step::Agent(_)) => matches!(step, Step::Owner | Step::Room(_)),
				_ => false,
			}
	}
}

impl Step {
	// A bot repair includes its own session and seats. Its operator links
	// are grants to other sessions and always require separate approval.
	fn bot(&self) -> Option<&str> {
		match self {
			Self::Agent(name) | Self::Session(name) => Some(name),
			Self::Seat(name, _) if name.as_ref() != SHARED => Some(name),
			_ => None,
		}
	}
}

impl std::fmt::Display for Step {
	fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
		match self {
			Self::Deployment => f.write_str("deployment"),
			Self::Owner => f.write_str("owner"),
			Self::Operation(session, id) => write!(f, "operation/{session}/{id}"),
			Self::Control(bot, session) => write!(f, "control/{bot}/{session}"),
			Self::Room(room) => write!(f, "room/{room}"),
			Self::Session(bot) => write!(f, "session/{bot}"),
			Self::Seat(bot, room) => write!(f, "seat/{bot}/{room}"),
			Self::Agent(bot) => write!(f, "bot/{bot}"),
			Self::Stop(bot) => write!(f, "stop/{bot}"),
			Self::Remove(bot) => write!(f, "remove/{bot}"),
		}
	}
}
impl serde::Serialize for Step {
	fn serialize<S: serde::Serializer>(&self, serializer: S) -> std::result::Result<S::Ok, S::Error> {
		serializer.collect_str(self)
	}
}
