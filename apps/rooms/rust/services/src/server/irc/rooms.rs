//! A bridged channel's durable entrance and exact membership capabilities.
use super::*;
use glowcap::Argument;
use rooms_application::room::{
	authority::{LINK, MANAGED_IDENTITY},
	membership::SUBSCRIBE,
	policy::{MembershipKind, RoomPolicy},
	queries::{CALLED, OFFERS, POLICY, PRIVATE},
};

pub(super) fn publish(shared: &Shared, publication: &Rc<Publication>) -> Result<(), String> {
	let entropy = rooms_application::server::irc::model::entropy_bytes(&publication.authority.borrow().room_entropy)
		.ok_or("invalid IRC room entropy")?;
	let held = publication.clone();
	let state = shared.borrow();
	let shared = shared.clone();
	let swiss = state
		.host
		.publish_durable_with_entropy(entropy, move || {
			Box::new(entrance(shared, held, MembershipKind::Participant))
		})
		.map_err(|e| format!("IRC channel is saved; publishing its entrance failed: {e}"))?;
	*publication.swiss.borrow_mut() = Some(swiss);
	Ok(())
}
pub(in crate::server) fn entrance(
	shared: Shared,
	publication: Rc<Publication>,
	kind: MembershipKind,
) -> impl FnMut(Option<&str>, &[Argument]) -> Result<Argument, String> {
	gated_entrance(shared, publication, kind, None)
}
pub(super) fn gated_entrance(
	shared: Shared,
	publication: Rc<Publication>,
	kind: MembershipKind,
	admission: Option<std::rc::Weak<RefCell<rooms_application::server::invitation::Admission>>>,
) -> impl FnMut(Option<&str>, &[Argument]) -> Result<Argument, String> {
	move |verb, args| {
		let verb = verb.ok_or("direct invocation is not supported")?;
		if !publication.active.get() {
			return Err(retired());
		}
		let admission = match &admission {
			Some(held) => Some(
				held.upgrade()
					.filter(|admission| admission.borrow().is_open())
					.ok_or_else(invitation::ended)?,
			),
			None => None,
		};
		if verb == LINK && admission.is_some() {
			return Err(super::super::rooms::INVITATION_TELLS_NO_LINK.into());
		}
		let (connection, session) = {
			let mut state = shared.borrow_mut();
			let caller = super::super::rooms::caller(&mut state)?;
			state.ingress(caller.0)?;
			caller
		};
		let result = call(&shared, &publication, kind, connection, &session, verb, args)?;
		if verb == SUBSCRIBE
			&& let Some(admission) = &admission
		{
			admission.borrow_mut().admit()?;
		}
		Ok(result)
	}
}
/// One call on a bridged channel's entrance, from a caller whose arrival is
/// already charged. The entrance's own reference charges it, and so does the
/// directory verb that names the channel.
pub(in crate::server) fn call(
	shared: &Shared,
	publication: &Rc<Publication>,
	kind: MembershipKind,
	connection: u64,
	session: &glowcap::Session,
	verb: &str,
	args: &[Argument],
) -> Result<Argument, String> {
	if !publication.active.get() || shared.borrow().irc.stopping {
		return Err(retired());
	}
	if verb == SUBSCRIBE {
		return subscribe(shared, publication, kind, connection, session, args);
	}
	if super::super::operations::carries_capability(args) {
		return Err(format!("IRC room {verb} does not take capabilities"));
	}
	if !args.is_empty() {
		return Err(format!("{verb} takes no arguments"));
	}
	let mut state = shared.borrow_mut();
	state.admit_work(connection, rooms_application::admission::Class::Read, 1)?;
	let core = state.irc.core.borrow();
	let bridge = core.bridge(&publication.key).ok_or_else(retired)?;
	match verb {
		CALLED => Ok(bridge.room.name().into()),
		PRIVATE => Ok("listed".into()),
		POLICY => Ok(Argument::List(RoomPolicy::Open.modes().map(Argument::from).into())),
		MANAGED_IDENTITY => Ok(state.authority.bridge_identity(&publication.id).into()),
		OFFERS => Ok(kind.as_str().into()),
		LINK => {
			super::super::rooms::may_tell_link(kind)?;
			state
				.link(publication.swiss.borrow().as_deref().ok_or_else(retired)?)
				.map(Argument::from)
		}
		_ => Err(format!("IRC room has no method {verb}")),
	}
}
fn subscribe(
	shared: &Shared,
	publication: &Rc<Publication>,
	kind: MembershipKind,
	connection: u64,
	session: &glowcap::Session,
	args: &[Argument],
) -> Result<Argument, String> {
	let [Argument::String(nick), Argument::Reference(inbox)] = args else {
		return Err("subscribe needs one name and inbox capability".into());
	};
	if publication.closing.get() {
		return Err(rooms_application::failure::FailureCode::AdmissionBusy.line("the server is removing this IRC room"));
	}
	let mut state = shared.borrow_mut();
	state
		.irc
		.core
		.borrow()
		.bridge(&publication.key)
		.ok_or_else(retired)?
		.room
		.admit_reader(connection, nick)
		.map_err(|e| e.reason())?;
	state.admit_join(connection, &publication.id)?;
	state.irc.next_member = state
		.irc
		.next_member
		.checked_add(1)
		.ok_or("IRC membership identities exhausted")?;
	let seat = Rc::new(members::Seat::new(state.irc.next_member, connection, kind));
	let capability = session
		.spawn(members::behavior(shared.clone(), publication.clone(), seat.clone()))
		.map_err(|e| e.to_string())?;
	let core = state.irc.core.clone();
	let effects = core
		.borrow_mut()
		.subscribe_reader(&publication.key, connection, nick, inbox.clone(), kind)?;
	let speaks = members::speaks(&state, publication, connection).is_ok();
	members::replace(&mut state, publication, &seat, speaks);
	let enabled = {
		let mut core = core.borrow_mut();
		core.seat_reader(&publication.key, connection, seat.id, state.claimant(connection));
		speaks
			&& core
				.bridge(&publication.key)
				.and_then(|bridge| core.identity(connection, &bridge.network))
				.is_some_and(|identity| identity.enabled)
	};
	if let Err(reason) = apply(&state, &publication.key, effects) {
		trouble(&state, "starting an IRC room subscription", reason);
	}
	members::show(&state, publication, connection);
	if enabled {
		members::start(&mut state, publication.clone(), seat);
	}
	// No subject facet and no files facet: IRC has no way to carry a file,
	// and a client that holds nothing there draws no attach control.
	Ok(Argument::List(vec![
		Argument::Reference(capability),
		kind.as_str().into(),
		Argument::Void,
		Argument::Void,
		state.authority.bridge_identity(&publication.id).into(),
	]))
}
