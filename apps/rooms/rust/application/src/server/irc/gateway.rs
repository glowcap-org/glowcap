//! The operator's IRC gateway, described as an ordinary bridge gateway: the
//! networks it retains, the channel bridges beneath them, each member's one
//! identity per network, and the description Rooms draws without knowing
//! IRC. The forms are IRC's own words. The answer readers read a submission
//! back against the form this file declared, so the field ids are the one
//! contract between the two halves.
mod feed;
mod kept;
pub mod projection;

use super::{
	MAX_BRIDGED_ROOMS, MAX_READERS_PER_CHANNEL,
	model::{BridgeIntent, NetworkChoice, channel_key, network_key},
	registration::{SaslPlain, automatic_nick},
	room::Room,
	seat::{Phase, View},
};
use crate::failure::FailureCode;
use alloc::{
	collections::{BTreeMap, BTreeSet},
	format,
	string::{String, ToString},
	vec::Vec,
};
use kept::{Choice, Kept};

/// The generic gateway verbs, shared by every bridge.
pub const OPEN_CONNECTION: &str = "openConnection";
pub const CONNECTION: &str = "connection";
pub const ADD_LEASE: &str = "addLease";
pub const REMOVE_LEASE: &str = "removeLease";
pub const CLOSE_CONNECTION: &str = "closeConnection";
pub const SNAPSHOT: &str = "snapshot";

/// Where the shared feed of one network stands.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FeedStatus {
	/// No channel enacts a transport.
	Dormant,
	Connecting,
	Up,
	Backoff,
}

#[derive(Debug)]
pub struct Network {
	pub choice: NetworkChoice,
	pub status: FeedStatus,
	pub problem: String,
}

/// One bridged channel: the room it became and the feed's word on it.
#[derive(Debug)]
pub struct Bridge<C, R> {
	pub network: String,
	pub room: Room<C, R>,
	pub status: FeedStatus,
	pub problem: String,
	/// Its intent is not kept yet, so nobody can see or enter the room.
	pub pending: bool,
}

/// One member's identity on one network, shared by every channel of it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Identity {
	/// The first membership's runtime id. Adapters supply ids that never
	/// repeat, so a retired identity cannot be mistaken for its successor.
	pub incarnation: u64,
	pub irc_nick: String,
	pub live_nick: String,
	pub enabled: bool,
	/// Whether IRC gave this identity its nick on the connection now open.
	/// Until then the nick may be somebody else's on the channel.
	pub registered: bool,
	pub sasl: Option<SaslPlain>,
	/// The channels this identity is seated on, by channel key.
	pub seats: BTreeSet<String>,
}

/// One member's seat on one bridged channel.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Seat {
	pub phase: Phase,
	pub live_nick: String,
}

#[derive(Debug)]
pub struct Gateway<C, R> {
	networks: BTreeMap<String, Network>,
	bridges: BTreeMap<String, Bridge<C, R>>,
	/// Identities by connection, then network key.
	identities: BTreeMap<C, BTreeMap<String, Identity>>,
	/// Seats by channel key, then connection.
	seats: BTreeMap<String, BTreeMap<C, Seat>>,
	kept: Kept,
}

impl<C, R> Default for Gateway<C, R> {
	fn default() -> Self {
		Self {
			networks: BTreeMap::new(),
			bridges: BTreeMap::new(),
			identities: BTreeMap::new(),
			seats: BTreeMap::new(),
			kept: Kept::default(),
		}
	}
}

pub use crate::server::Refusal;

impl<C: Copy + Ord, R: Clone> Gateway<C, R> {
	pub fn networks(&self) -> impl Iterator<Item = &Network> {
		self.networks.values()
	}
	pub fn network(&self, name: &str) -> Option<&Network> {
		self.networks.get(&network_key(name))
	}
	pub fn network_mut(&mut self, name: &str) -> Option<&mut Network> {
		self.networks.get_mut(&network_key(name))
	}
	pub fn bridges(&self) -> impl Iterator<Item = (&str, &Bridge<C, R>)> {
		self.bridges.iter().map(|(key, bridge)| (key.as_str(), bridge))
	}
	pub fn bridges_of(&self, network: &str) -> impl Iterator<Item = (&str, &Bridge<C, R>)> {
		let key = network_key(network);
		self.bridges
			.iter()
			.filter(move |(_, bridge)| bridge.network == key)
			.map(|(key, bridge)| (key.as_str(), bridge))
	}
	pub fn bridge(&self, key: &str) -> Option<&Bridge<C, R>> {
		self.bridges.get(key)
	}
	pub fn bridge_mut(&mut self, key: &str) -> Option<&mut Bridge<C, R>> {
		self.bridges.get_mut(key)
	}
	// Directory labels use Rooms name equality. IRC case mapping belongs
	// to network/channel identity and must not alias unrelated Rooms labels.
	fn named_bridge(&self, name: &str) -> Option<(&str, &Bridge<C, R>)> {
		let folded = name.to_lowercase();
		self.bridges
			.iter()
			.find(|(_, bridge)| bridge.room.name().to_lowercase() == folded)
			.map(|(key, bridge)| (key.as_str(), bridge))
	}
	/// The bridge whose room is called `name`, live.
	pub fn by_room_name(&self, name: &str) -> Option<(&str, &Bridge<C, R>)> {
		self.named_bridge(name).filter(|(_, bridge)| !bridge.pending)
	}
	pub fn by_publication(&self, id: &str) -> Option<(&str, &Bridge<C, R>)> {
		self.bridges
			.iter()
			.find(|(_, bridge)| !bridge.pending && bridge.room.publication_id() == id)
			.map(|(key, bridge)| (key.as_str(), bridge))
	}
	/// Pending publication retains its name until it stands or is removed.
	pub fn holds_name(&self, name: &str) -> bool {
		self.named_bridge(name).is_some()
	}
	pub fn listed(&self) -> impl Iterator<Item = crate::directory::RoomInfo> + '_ {
		self.listed_after(None).map(|(_, room)| room)
	}
	/// The running bridges in key order, each with the key it is held under,
	/// starting after `after` when a page cursor names one.
	pub fn listed_after(&self, after: Option<&str>) -> impl Iterator<Item = (&str, crate::directory::RoomInfo)> + '_ {
		let from = match after {
			Some(key) => core::ops::Bound::Excluded(key),
			None => core::ops::Bound::Unbounded,
		};
		self.bridges
			.range::<str, _>((from, core::ops::Bound::Unbounded))
			.filter(|(_, bridge)| !bridge.pending)
			.map(|(key, bridge)| (key.as_str(), bridge.room.info()))
	}
	/// Retain one network. A second claim on the same name must agree with
	/// the first exactly.
	pub fn open_network(&mut self, choice: NetworkChoice) -> Result<bool, Refusal> {
		choice.validate().map_err(Refusal::plain)?;
		let key = choice.key();
		if let Some(existing) = self.networks.get(&key) {
			if !existing.choice.same(&choice) {
				return Err(Refusal::plain(format!(
					"IRC network {} is already open with different connection settings",
					choice.network
				)));
			}
			return Ok(false);
		}
		self.networks.insert(
			key,
			Network {
				choice,
				status: FeedStatus::Dormant,
				problem: String::new(),
			},
		);
		Ok(true)
	}
	/// Delete one network and answer every channel key beneath it, which
	/// the caller retires.
	pub fn close_network(&mut self, name: &str) -> Result<Vec<String>, Refusal> {
		let key = network_key(name);
		if self.networks.remove(&key).is_none() {
			return Err(Refusal::plain(format!("IRC network {name} is not open")));
		}
		self.kept.close(name);
		Ok(self
			.bridges
			.iter()
			.filter(|(_, bridge)| bridge.network == key)
			.map(|(key, _)| key.clone())
			.collect())
	}
	/// Stand one channel beside the existing rooms. `taken` says whether the
	/// room name or publication id is already a room this directory lists.
	pub fn join_bridge(
		&mut self,
		network: &str,
		channel: &str,
		publication_id: &str,
		taken: &dyn Fn(&str, &str) -> bool,
	) -> Result<String, Refusal> {
		let owner = self
			.networks
			.get(&network_key(network))
			.ok_or_else(|| Refusal::plain(format!("IRC network {network} is not open")))?;
		let key = channel_key(&owner.choice.network, channel);
		if self.bridges.contains_key(&key) {
			return Err(Refusal::plain(format!(
				"{}/{channel} is already bridged",
				owner.choice.network
			)));
		}
		// A bridge still being kept holds its place, or two joins at once could
		// both take the last one.
		if self.bridges.len() >= MAX_BRIDGED_ROOMS {
			return Err(Refusal {
				code: Some(FailureCode::TooManyRooms),
				detail: format!("this directory already bridges {MAX_BRIDGED_ROOMS} channels"),
			});
		}
		let room = Room::new(
			&owner.choice.network,
			channel,
			&owner.choice.nick,
			publication_id,
			&owner.choice.endpoint(),
		)
		.map_err(Refusal::plain)?;
		if self.holds_name(room.name()) || taken(room.name(), publication_id) {
			return Err(Refusal {
				code: Some(FailureCode::RoomExists),
				detail: format!("room \"{}\" already exists", room.name()),
			});
		}
		let name = room.name().to_string();
		self.bridges.insert(
			key,
			Bridge {
				network: network_key(network),
				room,
				status: FeedStatus::Connecting,
				problem: String::new(),
				pending: true,
			},
		);
		Ok(name)
	}
	/// The bridge stands: its intent is kept and its authority published.
	pub fn started(&mut self, key: &str) {
		if let Some(bridge) = self.bridges.get_mut(key) {
			bridge.pending = false;
			// Committing the first channel starts connection work. Snapshots
			// must expose that pending state before the socket worker is polled.
			if let Some(network) = self
				.networks
				.get_mut(&bridge.network)
				.filter(|n| n.status == FeedStatus::Dormant)
			{
				network.status = FeedStatus::Connecting;
			}
		}
	}
	/// Take one bridge out, answering the room and its seated connections
	/// so the caller can end their memberships and the feed can part.
	pub fn part_bridge(&mut self, key: &str) -> Option<Bridge<C, R>> {
		let bridge = self.bridges.remove(key)?;
		for (connection, _) in self.seats.remove(key).unwrap_or_default() {
			if let Some(identity) = self.identity_mut(connection, &bridge.network) {
				identity.seats.remove(key);
			}
		}
		Some(bridge)
	}
	pub fn intent(&self, key: &str) -> Option<BridgeIntent> {
		let bridge = self.bridges.get(key)?;
		let network = self.networks.get(&bridge.network)?;
		Some(BridgeIntent {
			network: network.choice.network.clone(),
			channel: bridge.room.channel().into(),
			publication_id: bridge.room.publication_id().into(),
			operator_permission: true,
		})
	}
	// ── Seats and identities ────────────────────────────────────────────
	pub fn identity(&self, connection: C, network: &str) -> Option<&Identity> {
		self.identities.get(&connection)?.get(&network_key(network))
	}
	pub fn identity_mut(&mut self, connection: C, network: &str) -> Option<&mut Identity> {
		self.identities.get_mut(&connection)?.get_mut(&network_key(network))
	}
	pub fn seat(&self, key: &str, connection: C) -> Option<&Seat> {
		self.seats.get(key)?.get(&connection)
	}
	fn seats_of(&self, key: &str) -> impl Iterator<Item = (C, &Seat)> {
		self.seats
			.get(key)
			.into_iter()
			.flat_map(|seats| seats.iter().map(|(c, seat)| (*c, seat)))
	}
	/// The view the room states for one member's seat.
	pub fn view(&self, key: &str, connection: C) -> Option<View> {
		feed::view(self, key, connection)
	}
	/// Seat one reader who just subscribed, and state the phase the room shows
	/// now. When the connection holds no identity for the network, it takes the
	/// one its proved `member` is linked as, and is linking from the start.
	/// Anyone else is Rooms only until they ask to link, with their Rooms name
	/// as the nick to link under. A reader who cannot speak holds no seat on the
	/// network.
	pub fn seat_reader(&mut self, key: &str, connection: C, incarnation: u64, member: Option<&str>) {
		let Some(bridge) = self.bridges.get(key) else { return };
		let Ok(nick) = bridge.room.speaker(connection) else {
			return;
		};
		if self.seat(key, connection).is_some() {
			return;
		}
		let network = bridge.network.clone();
		let kept = member.and_then(|member| self.kept.recall(member, &network));
		let identity = self
			.identities
			.entry(connection)
			.or_default()
			.entry(network)
			.or_insert_with(|| {
				let enabled = kept.is_some();
				let choice = kept.cloned().unwrap_or_else(|| Choice {
					irc_nick: automatic_nick(nick),
					sasl: None,
				});
				Identity {
					incarnation,
					live_nick: choice.irc_nick.clone(),
					irc_nick: choice.irc_nick,
					enabled,
					registered: false,
					sasl: choice.sasl,
					seats: BTreeSet::new(),
				}
			});
		identity.seats.insert(key.into());
		let live_nick = identity.live_nick.clone();
		let enabled = identity.enabled;
		self.seats.entry(key.into()).or_default().insert(
			connection,
			Seat {
				phase: if enabled { Phase::Connecting } else { Phase::Rooms },
				live_nick,
			},
		);
	}
	/// Keep the identity this connection is linked as for the proved `member`'s
	/// next one. Called once the link they asked for is made.
	pub fn keep_identity(&mut self, connection: C, network: &str, member: &str) {
		let Some(identity) = self.identity(connection, network) else {
			return;
		};
		let choice = Choice {
			irc_nick: identity.irc_nick.clone(),
			sasl: identity.sasl.clone(),
		};
		self.kept.put(member, network, choice);
	}
	/// Forget what the proved `member` was linked as. Called only when they ask
	/// to be off IRC, because another of their connections may be linked as it.
	pub fn forget_kept(&mut self, network: &str, member: &str) {
		self.kept.forget(member, network);
	}
	/// A seat's phase or nick changed. Answers whether anything did.
	pub fn show_seat(&mut self, key: &str, connection: C, phase: Phase, nick: Option<&str>) -> bool {
		let Some(seat) = self.seats.get_mut(key).and_then(|seats| seats.get_mut(&connection)) else {
			return false;
		};
		let nick = nick.unwrap_or(&seat.live_nick).to_string();
		if seat.phase == phase && seat.live_nick == nick {
			return false;
		}
		seat.phase = phase;
		seat.live_nick = nick;
		true
	}
	/// Reflect one identity across every channel it is seated on. Answers
	/// the channel keys whose seat changed.
	pub fn show_identity(&mut self, connection: C, network: &str, phase: Phase, nick: Option<&str>) -> Vec<String> {
		let Some(identity) = self.identity_mut(connection, network) else {
			return Vec::new();
		};
		if let Some(nick) = nick {
			identity.live_nick = nick.into();
		}
		let live = identity.live_nick.clone();
		let keys: Vec<String> = identity.seats.iter().cloned().collect();
		keys.into_iter()
			.filter(|key| self.show_seat(key, connection, phase, Some(&live)))
			.collect()
	}
	/// Retire one seat. Answers whether the identity has no seats left and
	/// so goes with it.
	pub fn retire_seat(&mut self, key: &str, connection: C) -> Option<bool> {
		let bridge = self.bridges.get(key)?;
		let network = bridge.network.clone();
		self.seats.get_mut(key)?.remove(&connection)?;
		let Some(identity) = self.identity_mut(connection, &network) else {
			return Some(false);
		};
		identity.seats.remove(key);
		if identity.seats.is_empty() {
			self.forget_identity(connection, &network);
			return Some(true);
		}
		Some(false)
	}
	fn forget_identity(&mut self, connection: C, network: &str) {
		let key = network_key(network);
		if let Some(by_network) = self.identities.get_mut(&connection) {
			by_network.remove(&key);
			if by_network.is_empty() {
				self.identities.remove(&connection);
			}
		}
	}
	/// Whether one more speaker fits on the channel beside those linked or
	/// linking already.
	pub fn speaker_fits(&self, key: &str, connection: C) -> Result<(), Refusal> {
		let occupied = self
			.seats_of(key)
			.filter(|(held, seat)| *held != connection && seat.phase.occupies())
			.count();
		if occupied >= MAX_READERS_PER_CHANNEL {
			return Err(Refusal::plain(format!(
				"this room seats at most {MAX_READERS_PER_CHANNEL} IRC speakers; the seat list is full"
			)));
		}
		Ok(())
	}
	pub fn network_of_bridge(&self, key: &str) -> Option<&Network> {
		let bridge = self.bridges.get(key)?;
		self.networks.get(&bridge.network)
	}
}

#[cfg(test)]
mod tests;
