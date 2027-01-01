//! Member capabilities hold one exact Rooms seat. IRC identities are shared
//! across that member's channels on a network, and sockets remain host.
use super::*;
use crate::irc::{Delivery, WriteError, member::Membership};
mod identity;
pub(super) use identity::Identity;
const KIND: &str = rooms_application::protocol_data::MEMBERSHIP_KIND;
use glowcap::Argument;
use rooms_application::{
	bridge,
	room::{
		authority::{MANAGED_IDENTITY, ROOM_IDENTITY, room_identity},
		membership::{AWAY, LEAVE, STEP_OUT, ends_seat},
		policy::MembershipKind,
		post::Shape,
	},
	server::irc::{
		room::{Asked, Post},
		seat::{self, Phase},
	},
};

struct Lease {
	identity: Rc<Identity>,
	channel: Membership,
}
pub(super) struct Seat {
	pub(super) id: u64,
	connection: u64,
	kind: MembershipKind,
	active: Cell<bool>,
	ended: tokio::sync::watch::Sender<bool>,
	channel: RefCell<Option<Rc<Lease>>>,
}
impl Seat {
	pub fn new(id: u64, connection: u64, kind: MembershipKind) -> Self {
		Self {
			id,
			connection,
			kind,
			active: Cell::new(true),
			ended: tokio::sync::watch::channel(false).0,
			channel: RefCell::new(None),
		}
	}
	fn end(&self) {
		self.active.set(false);
		self.ended.send_replace(true);
	}
}
fn valid(state: &State, publication: &Publication, seat: &Rc<Seat>) -> Result<(), String> {
	if !publication.active.get() || state.irc.stopping {
		return Err(retired());
	}
	if !seat.active.get()
		|| !publication
			.seats
			.borrow()
			.get(&seat.connection)
			.is_some_and(|held| Rc::ptr_eq(held, seat))
	{
		return Err(rooms_application::failure::FailureCode::NotRoomMember.line("this IRC bridge membership has ended"));
	}
	Ok(())
}
fn identity_current(state: &State, identity: &Rc<Identity>) -> bool {
	state
		.irc
		.identities
		.get(&(identity.connection, identity.network.clone()))
		.is_some_and(|held| Rc::ptr_eq(held, identity))
}
pub(super) fn show(state: &State, publication: &Publication, connection: u64) {
	let effects = {
		let core = state.irc.core.borrow();
		let (Some(bridge), Some(view)) = (core.bridge(&publication.key), core.view(&publication.key, connection))
		else {
			return;
		};
		bridge.room.seat_changed(connection, view)
	};
	if let Err(reason) = apply(state, &publication.key, effects) {
		trouble(state, "IRC seat update", reason);
	}
}
fn phase(state: &State, publication: &Publication, connection: u64, phase: Phase, nick: Option<&str>) {
	if state
		.irc
		.core
		.borrow_mut()
		.show_seat(&publication.key, connection, phase, nick)
	{
		show(state, publication, connection);
	}
}
pub(super) fn retire(state: &mut State, publication: &Publication, connection: u64, ended: Option<&str>) {
	let Some(seat) = publication.seats.borrow_mut().remove(&connection) else {
		return;
	};
	seat.end();
	publication
		.invitations
		.borrow_mut()
		.retain(|invitation| invitation.minter != connection);
	retire_speaker(state, publication, &seat);
	let effects = state
		.irc
		.core
		.borrow_mut()
		.bridge_mut(&publication.key)
		.map(|bridge| bridge.room.retire(connection, ended));
	if let Some(effects) = effects
		&& let Err(reason) = apply(state, &publication.key, effects)
	{
		trouble(state, "retiring an IRC seat", reason);
	}
}
fn retire_speaker(state: &mut State, publication: &Publication, seat: &Seat) {
	if let Some(lease) = seat.channel.borrow_mut().take()
		&& let Err(reason) = lease.channel.part()
	{
		trouble(state, "parting an IRC member", reason);
	}
	let core = state.irc.core.clone();
	let network = core
		.borrow()
		.bridge(&publication.key)
		.map(|bridge| bridge.network.clone());
	let last = core.borrow_mut().retire_seat(&publication.key, seat.connection);
	if last == Some(true)
		&& let Some(network) = network
		&& let Some(identity) = state.irc.identities.remove(&(seat.connection, network))
	{
		identity.member.stop();
	}
}
/// Whether the room lets this member speak, or its reason why not.
pub(super) fn speaks(state: &State, publication: &Publication, connection: u64) -> Result<(), String> {
	state
		.irc
		.core
		.borrow()
		.bridge(&publication.key)
		.ok_or_else(retired)?
		.room
		.speaker(connection)
		.map(|_| ())
		.map_err(|e| e.reason())
}
/// Replace only capability custody when speaking authority continues. Reader
/// replacement has already committed synchronously in the portable room.
pub(super) fn replace(state: &mut State, publication: &Rc<Publication>, seat: &Rc<Seat>, speaks: bool) {
	let old = publication.seats.borrow_mut().insert(seat.connection, seat.clone());
	let Some(old) = old else { return };
	old.end();
	if speaks {
		if let Some(lease) = old.channel.borrow_mut().take() {
			*seat.channel.borrow_mut() = Some(lease.clone());
			watch_lease(state, publication.clone(), seat.clone(), lease);
		}
	} else {
		retire_speaker(state, publication, &old);
	}
}
pub(super) fn start(state: &mut State, publication: Rc<Publication>, seat: Rc<Seat>) {
	let shared = state.shared();
	let mut ended = seat.ended.subscribe();
	state.irc.tasks.spawn_local(async move {
		let outcome = tokio::select! {
			biased;
			_ = ended.changed() => return,
			outcome = membership(&shared, &publication, &seat) => outcome,
		};
		if let Err(reason) = outcome {
			note(&shared.borrow(), &publication, &seat, &reason);
		}
	});
}
/// Say in the room why a link its member did not ask for just now failed. One
/// who took themself off IRC meanwhile is not told that it ended.
fn note(state: &State, publication: &Rc<Publication>, seat: &Rc<Seat>, reason: &str) {
	if valid(state, publication, seat).is_err() {
		return;
	}
	let effects = {
		let core = state.irc.core.borrow();
		core.seat(&publication.key, seat.connection)
			.filter(|held| held.phase != Phase::Rooms)
			.and_then(|_| core.bridge(&publication.key))
			.map(|bridge| bridge.room.note_to(seat.connection, reason))
	};
	if let Some(effects) = effects
		&& let Err(reason) = apply(state, &publication.key, effects)
	{
		trouble(state, "reporting IRC membership failure", reason);
	}
}
async fn membership(shared: &Shared, publication: &Rc<Publication>, seat: &Rc<Seat>) -> Result<Membership, String> {
	match identity::ensure(shared, publication, seat).await {
		Ok(identity) => join_on(shared, publication, seat, identity).await,
		Err(reason) => {
			let state = shared.borrow();
			let linking = state
				.irc
				.core
				.borrow()
				.seat(&publication.key, seat.connection)
				.is_some_and(|seat| seat.phase == Phase::Connecting);
			if linking && valid(&state, publication, seat).is_ok() {
				phase(&state, publication, seat.connection, Phase::Failed, None);
			}
			Err(reason)
		}
	}
}
async fn join_on(
	shared: &Shared,
	publication: &Rc<Publication>,
	seat: &Rc<Seat>,
	identity: Rc<Identity>,
) -> Result<Membership, String> {
	let result = join_current(shared, publication, seat, identity.clone()).await;
	if result.is_err() {
		let state = shared.borrow();
		if valid(&state, publication, seat).is_ok() && identity_current(&state, &identity) {
			phase(&state, publication, seat.connection, Phase::Failed, None);
		}
	}
	result
}
async fn join_current(
	shared: &Shared,
	publication: &Rc<Publication>,
	seat: &Rc<Seat>,
	identity: Rc<Identity>,
) -> Result<Membership, String> {
	{
		let state = shared.borrow();
		valid(&state, publication, seat)?;
		state
			.irc
			.core
			.borrow()
			.speaker_fits(&publication.key, seat.connection)
			.map_err(|e| e.reason())?;
		if seat.channel.borrow().is_none() {
			phase(&state, publication, seat.connection, Phase::Connecting, None);
		}
	}
	let nick = identity.member.ready().await?;
	let lease = {
		let mut state = shared.borrow_mut();
		valid(&state, publication, seat)?;
		if !identity_current(&state, &identity) {
			return Err("the IRC identity was replaced".into());
		}
		let existing = seat
			.channel
			.borrow()
			.clone()
			.filter(|lease| Rc::ptr_eq(&lease.identity, &identity));
		match existing {
			Some(lease) => lease,
			None => {
				let channel = {
					let core = state.irc.core.borrow();
					identity
						.member
						.join(core.bridge(&publication.key).ok_or_else(retired)?.room.channel())?
				};
				let lease = Rc::new(Lease {
					identity: identity.clone(),
					channel,
				});
				*seat.channel.borrow_mut() = Some(lease.clone());
				watch_lease(&mut state, publication.clone(), seat.clone(), lease.clone());
				lease
			}
		}
	};
	lease.channel.ready().await?;
	{
		let state = shared.borrow();
		valid(&state, publication, seat)?;
		if !identity_current(&state, &identity) {
			return Err("the IRC identity was replaced".into());
		}
		phase(&state, publication, seat.connection, Phase::Linked, Some(&nick));
	}
	Ok(lease.channel.clone())
}

fn watch_lease(state: &mut State, publication: Rc<Publication>, seat: Rc<Seat>, held: Rc<Lease>) {
	let shared = state.shared();
	let mut ended = seat.ended.subscribe();
	state.irc.tasks.spawn_local(async move {
		tokio::select! {
			biased;
			_ = ended.changed() => return,
			_ = held.channel.down() => {},
		}
		let state = shared.borrow();
		if valid(&state, &publication, &seat).is_ok()
			&& seat
				.channel
				.borrow()
				.as_ref()
				.is_some_and(|current| Rc::ptr_eq(current, &held))
		{
			seat.channel.borrow_mut().take();
		}
	});
}

/// Deliver one post to IRC as the member who said it. Its name is let go when
/// IRC never got it, so the member can send the same message again.
fn say(
	shared: &Shared,
	publication: &Rc<Publication>,
	seat: &Rc<Seat>,
	shape: Shape,
	args: &[Argument],
) -> Result<Argument, String> {
	let mut state = shared.borrow_mut();
	let (caller, _) = super::super::rooms::caller(&mut state)?;
	state.ingress(caller)?;
	// Bound before the line is read; IRC cannot carry a payload larger than its
	// entire line limit.
	if args
		.first()
		.and_then(Argument::as_str)
		.is_some_and(|text| text.len() > 512)
	{
		return Err("this IRC post exceeds the line limit".into());
	}
	let values: Vec<_> = args.iter().map(rooms_glowcap::Value).collect();
	let asked = Asked::read(shape, &values).map_err(|e| e.reason())?;
	let core = state.irc.core.clone();
	let repeated = core
		.borrow_mut()
		.bridge_mut(&publication.key)
		.ok_or_else(retired)?
		.room
		.repeated(seat.connection, asked)
		.map_err(|e| e.reason())?;
	if let Some(effects) = repeated {
		apply(&state, &publication.key, effects)?;
		return Ok(Argument::Void);
	}
	let work = state.reserve()?;
	state.admit_message(caller, asked.text.len())?;
	let post = core
		.borrow_mut()
		.bridge_mut(&publication.key)
		.ok_or_else(retired)?
		.room
		.prepare_post(seat.connection, asked)
		.map_err(|e| e.reason())?;
	let line = post.line;
	let key = publication.key.clone();
	let (shared, publication, seat) = (shared.clone(), publication.clone(), seat.clone());
	super::super::answer::later(&state, work, rooms_application::protocol_data::POST, async move {
		let delivered = deliver(&shared, &publication, &seat, &post).await;
		let state = shared.borrow();
		if !publication.active.get() {
			return delivered.map(|()| Argument::Void).map_err(|error| error.said());
		}
		let effects = {
			let mut core = state.irc.core.borrow_mut();
			let room = &mut core.bridge_mut(&publication.key).ok_or_else(retired)?.room;
			if let Err(error) = delivered {
				if error.delivery == Delivery::NotWritten {
					room.abandon_post(line);
				}
				return Err(error.said());
			}
			room.commit_post(&post)
		};
		apply(&state, &publication.key, effects)?;
		Ok(Argument::Void)
	})
	.inspect_err(|_| {
		// Nothing runs that would send it.
		if let Some(bridge) = core.borrow_mut().bridge_mut(&key) {
			bridge.room.abandon_post(line);
		}
	})
}
async fn deliver(
	shared: &Shared,
	publication: &Rc<Publication>,
	seat: &Rc<Seat>,
	post: &Post<u64>,
) -> Result<(), WriteError> {
	let channel = membership(shared, publication, seat)
		.await
		.map_err(WriteError::unwritten)?;
	let written = match post.text.strip_prefix("/me ") {
		Some(action) => channel.action(action),
		None => channel.say(&post.text),
	};
	written.map_err(WriteError::unwritten)?.wait().await
}

pub(super) fn behavior(
	shared: Shared,
	publication: Rc<Publication>,
	seat: Rc<Seat>,
) -> impl FnMut(Option<&str>, &[Argument]) -> Result<Argument, String> {
	move |verb, args| {
		let verb = verb.ok_or("direct invocation is not supported")?;
		if super::super::operations::carries_capability(args) {
			return Err(format!("IRC membership {verb} does not take capabilities"));
		}
		let held = valid(&shared.borrow(), &publication, &seat);
		// The seat that replaced this one stays, as an ordinary room's does.
		if held.is_err() && ends_seat(verb) && args.is_empty() {
			return Ok(Argument::Void);
		}
		held?;
		// A post and a bridge form are answered later, so each charges itself
		// once it has its seat.
		let posting = Asked::shape(verb);
		if posting.is_none() && verb != bridge::SUBMIT {
			let mut state = shared.borrow_mut();
			let (caller, _) = super::super::rooms::caller(&mut state)?;
			let class = match verb {
				LEAVE | STEP_OUT => rooms_application::admission::Class::Cleanup,
				AWAY => rooms_application::admission::Class::Transient,
				rooms_application::room::invitation::MINT => rooms_application::admission::Class::Create,
				_ => rooms_application::admission::Class::Read,
			};
			if !ends_seat(verb) {
				state.ingress(caller)?;
			}
			if verb == AWAY {
				let (subject, _, _) = state.admission_context(caller)?;
				let now = state.now();
				state.admission.transient(subject, &publication.id, now)?;
			} else {
				state.admit_work(caller, class, 1)?;
			}
		}
		if let Some(shape) = posting {
			return say(&shared, &publication, &seat, shape, args);
		}
		match verb {
			rooms_application::room::invitation::MINT => invitation::mint(&shared, &publication, seat.connection, args),
			KIND if args.is_empty() => Ok(seat.kind.as_str().into()),
			// A seat says which room it is in, as an ordinary room's does.
			MANAGED_IDENTITY if args.is_empty() => {
				Ok(shared.borrow().authority.bridge_identity(&publication.id).into())
			}
			ROOM_IDENTITY if args.is_empty() => {
				room_identity(publication.swiss.borrow().as_deref().ok_or_else(retired)?)
					.map(Argument::from)
					.map_err(|e| e.to_string())
			}
			LEAVE | STEP_OUT if args.is_empty() => {
				// A page that closes leaves too, so leaving forgets nothing the
				// member chose. Disconnecting from IRC does.
				retire(&mut shared.borrow_mut(), &publication, seat.connection, None);
				Ok(Argument::Void)
			}
			AWAY => {
				let [Argument::String(why)] = args else {
					return Err("away needs one reason".into());
				};
				let state = shared.borrow();
				let effects = state
					.irc
					.core
					.borrow_mut()
					.bridge_mut(&publication.key)
					.ok_or_else(retired)?
					.room
					.away(seat.connection, why)
					.map_err(|e| e.reason())?;
				apply(&state, &publication.key, effects)?;
				Ok(Argument::Void)
			}
			bridge::SUBMIT => {
				speaks(&shared.borrow(), &publication, seat.connection)?;
				let [Argument::String(action), Argument::String(raw)] = args else {
					return Err("submitBridgeForm needs an action and its answers".into());
				};
				let answers = bridge::Answers::decode(raw).map_err(|e| e.to_string())?;
				let mut state = shared.borrow_mut();
				let (caller, _) = super::super::rooms::caller(&mut state)?;
				state.ingress(caller)?;
				let work = state.reserve()?;
				state.admit_work(caller, rooms_application::admission::Class::Read, 1)?;
				let tls = state
					.irc
					.core
					.borrow()
					.network_of_bridge(&publication.key)
					.ok_or_else(retired)?
					.choice
					.tls;
				let asked = match action.as_str() {
					seat::LINK_ACTION => identity::Asked::Link(seat::read_identity(&answers, tls)?),
					seat::CANCEL_ACTION => identity::Asked::Cancel,
					seat::DISCONNECT_ACTION => identity::Asked::Disconnect,
					_ => return Err(format!("this bridge form has no action {action}")),
				};
				let (shared, publication, seat) = (shared.clone(), publication.clone(), seat.clone());
				super::super::answer::later(&state, work, bridge::SUBMIT, async move {
					identity::change(&shared, &publication, &seat, asked)
						.await
						.map(|()| Argument::Void)
				})
			}
			bridge::ASK if args.is_empty() => {
				let state = shared.borrow();
				let core = state.irc.core.borrow();
				let Some(view) = core.view(&publication.key, seat.connection) else {
					return Ok(Argument::Void);
				};
				let network = core.network_of_bridge(&publication.key).ok_or_else(retired)?;
				let account = core
					.identity(seat.connection, &network.choice.network)
					.and_then(|identity| identity.sasl.as_ref())
					.map(|login| login.account.as_str());
				let linking = identity::stoppable(&state, seat.connection, &network.choice.network);
				seat::identity_form(&view, linking, account, &network.choice.endpoint(), network.choice.tls)
					.map_err(|e| e.to_string())?
					.encode()
					.map(Argument::from)
					.map_err(|e| e.to_string())
			}
			_ => Err(format!("IRC membership has no method {verb} with these arguments")),
		}
	}
}
