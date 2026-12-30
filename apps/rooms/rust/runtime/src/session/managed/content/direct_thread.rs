//! Direct inbox facades keep their exact route selected on every forward.
use super::*;
use glowcap::loam::{Delivery, ReadInterface, ReadMethod};
use rooms_application::content::session::records::continuation::{Peer, Route as PeerRoute};
use rooms_application::direct::standing::{PUBLISH, READ, READER, WITHDRAW};
use rooms_glowcap::client::direct::continuation::{OFFER, REDEEM, REDEEMER, RETIRE, SENDER, VERIFY};
use std::rc::Rc;

pub(in crate::session::managed) const OWN: &str = "own-direct-thread";

type Inbox = custody::FieldKey<custody::DirectInbox>;
type Route = custody::FieldKey<custody::DirectAccess>;

pub(super) fn handles(verb: &str) -> bool {
	use super::super::continuation::{HANDOFF, LOOKUP, RECEIVE};
	matches!(
		verb,
		OWN | RECEIVE | LOOKUP | HANDOFF | SENDER | REDEEMER | READER | PUBLISH | WITHDRAW
	)
}

fn peer_request(verb: &str) -> bool {
	use super::super::continuation::{HANDOFF, LOOKUP, RECEIVE};
	matches!(verb, RECEIVE | LOOKUP | HANDOFF)
}

fn selected_inbox(input: Invocation<'_>) -> Result<Invocation<'_>> {
	let [_, _, Argument::Reference(_)] = input.args else {
		return Err(refuse("a direct thread read requires the owner and installed callback"));
	};
	Ok(Invocation {
		args: &input.args[1..3],
		..input
	})
}

struct SelectedRoute<'a> {
	access: Route,
	inbox: Option<Inbox>,
	link: Option<&'a str>,
}

fn selected_key<K>(value: &Argument, role: custody::Role) -> Result<custody::FieldKey<K>> {
	let coordinate = custody::Coordinate::decode(text(value)?).map_err(|_| refuse("invalid direct route"))?;
	if coordinate.role != role {
		return Err(refuse("a direct route operation requires matching custody roles"));
	}
	Ok(coordinate.key.retag())
}

fn route<'a>(verb: &str, args: &'a [Argument]) -> Result<SelectedRoute<'a>> {
	let (access, inbox, link) = match args {
		[value] if matches!(verb, READER | SENDER) => (value, None, None),
		[access, inbox] if matches!(verb, REDEEMER | SENDER) => {
			(access, Some(selected_key(inbox, custody::Role::DirectInbox)?), None)
		}
		[value, Argument::String(link)]
			if matches!(verb, PUBLISH | WITHDRAW) && rooms_application::room::subject::link_shaped(link) =>
		{
			(value, None, Some(link.as_str()))
		}
		_ => {
			return Err(refuse(
				"a direct route operation requires its exact route and, for publication, a bounded watch link",
			));
		}
	};
	Ok(SelectedRoute {
		access: selected_key(access, custody::Role::DirectAccess)?,
		inbox,
		link,
	})
}

fn direct(record: &MetadataRecord, route: Route) -> Result<&workspace::Direct> {
	record
		.intent
		.conversations
		.as_slice()
		.iter()
		.find_map(|row| match row {
			workspace::Conversation::Direct(row) if row.installed_access() == Some(route) => Some(row.as_ref()),
			_ => None,
		})
		.ok_or_else(|| refuse("the direct route is no longer installed"))
}

impl SelectedRoute<'_> {
	fn direct<'a>(&self, record: &'a MetadataRecord) -> Result<&'a workspace::Direct> {
		let row = direct(record, self.access)?;
		if self.inbox.is_some_and(|inbox| row.inbox != Some(inbox)) {
			return Err(refuse("the direct callback is no longer installed"));
		}
		Ok(row)
	}
}

fn reciprocal(input: Invocation<'_>, record: &MetadataRecord) -> Result<(Inbox, Route)> {
	let selected = inbox::selection(selected_inbox(input)?)?;
	let workspace::InboxSelection::Direct { inbox, .. } = selected else {
		return Err(refuse("a direct thread read requires a direct inbox"));
	};
	let route = record
		.intent
		.conversations
		.as_slice()
		.iter()
		.find_map(|row| match row {
			workspace::Conversation::Direct(row) if selected.owns_direct_inbox(row) => row.installed_access(),
			_ => None,
		})
		.ok_or_else(|| refuse("the reciprocal route is not installed"))?;
	Ok((inbox, route))
}

fn peer_callback(input: Invocation<'_>) -> Result<Invocation<'_>> {
	let [_, _, Argument::Reference(_), Argument::Integer(_)] = input.args else {
		return Err(refuse("direct continuation requires an installed callback"));
	};
	Ok(Invocation {
		args: &input.args[..3],
		..input
	})
}

pub(super) fn requirement(input: Invocation<'_>, root: &Ref) -> Result<Requirement> {
	if peer_request(input.verb) {
		super::super::retained::authorize(input, root)?;
		inbox::selection(selected_inbox(peer_callback(input)?)?)?;
		let permission = if input.verb == super::super::continuation::RECEIVE {
			Permission::ObserveWorkspace
		} else {
			Permission::InteractWorkspace
		};
		return Requirement::new(&[permission.key()], &[]);
	}
	if input.verb == OWN {
		super::super::retained::authorize(input, root)?;
		inbox::selection(selected_inbox(input)?)?;
	} else {
		let route = route(input.verb, input.args)?;
		if input.delivery == Delivery::Forwarding {
			route.direct(&records::metadata(input)?)?;
		}
	}
	let key = if matches!(input.verb, PUBLISH | WITHDRAW | SENDER | REDEEMER) {
		Permission::InteractWorkspace
	} else {
		Permission::ObserveWorkspace
	};
	Requirement::new(&[key.key()], &[])
}

pub(super) fn references(input: Invocation<'_>, root: &Ref, record: &MetadataRecord) -> Result<Vec<ReferenceRequest>> {
	if peer_request(input.verb) {
		super::super::retained::authorize(input, root)?;
		let callback = peer_callback(input)?;
		let mut requests = inbox::references(selected_inbox(callback)?, record)?;
		let (_, route) = reciprocal(callback, record)?;
		let location = route_location(record, route)?;
		requests.push(ReferenceRequest::RestorePage {
			page: location
				.page
				.checked_sub(1)
				.ok_or_else(|| refuse("invalid direct route page"))?,
			field: location.field,
		});
		return Ok(requests);
	}
	if input.verb == OWN {
		super::super::retained::authorize(input, root)?;
		return inbox::references(selected_inbox(input)?, record);
	}
	let route = route(input.verb, input.args)?;
	route.direct(record)?;
	if matches!(input.verb, PUBLISH | WITHDRAW) || input.delivery == Delivery::Forwarding {
		return Ok(Vec::new());
	}
	let location = route_location(record, route.access)?;
	Ok(vec![ReferenceRequest::RestorePage {
		page: location
			.page
			.checked_sub(1)
			.ok_or_else(|| refuse("invalid direct route page"))?,
		field: location.field,
	}])
}

fn route_location(record: &MetadataRecord, route: Route) -> Result<records::Location> {
	record
		.custody
		.get(custody::Coordinate::new(custody::Role::DirectAccess, route))
		.map(|field| records::location(&field))
		.ok_or_else(|| refuse("the reciprocal route is absent"))
}

pub(super) fn invoke<P: Tasks + Deadline + Clone + 'static>(
	owner: &Rc<State<P>>,
	call: &mut Call<'_>,
	input: Invocation<'_>,
) -> Result<Argument> {
	if input.verb == super::super::continuation::RECEIVE {
		return receive_update(owner, call, input);
	}
	if peer_request(input.verb) {
		return super::super::continuation::invoke_redemption(owner, call, input);
	}
	if input.verb == OWN {
		super::super::retained::authorize(input, &owner.writer.root()?)?;
		inbox::invoke(call, selected_inbox(input)?)?;
		let (inbox, route) = reciprocal(input, &records::metadata(input)?)?;
		return owner.memberships.direct_thread(inbox, route);
	}
	let route = route(input.verb, input.args)?;
	let record = records::metadata(input)?;
	let direct = route.direct(&record)?;
	// The initial offer needs only the outgoing peer route. Retirement and
	// redemption select the reciprocal route, including the installed inbox.
	if !matches!(input.verb, SENDER | REDEEMER) {
		let inbox = direct
			.inbox
			.ok_or_else(|| refuse("the direct thread inbox is not installed"))?;
		if let Some(link) = route.link {
			owner
				.memberships
				.publish_direct_thread(inbox, route.access, link, input.verb == PUBLISH)?;
			return Ok(Argument::Void);
		}
	}
	let target = records::Field::Retained(route_location(&record, route.access)?).resolve(call, input)?;
	let methods: &[ReadMethod<'_>] = match input.verb {
		SENDER if route.inbox.is_some() => &[ReadMethod {
			verb: RETIRE,
			results: &[],
		}],
		SENDER => &[ReadMethod {
			verb: OFFER,
			results: &[],
		}],
		REDEEMER => &[
			ReadMethod {
				verb: REDEEM,
				results: &[],
			},
			ReadMethod {
				verb: VERIFY,
				results: &[],
			},
		],
		_ => &[ReadMethod {
			verb: READ,
			results: &[],
		}],
	};
	call.disclose_reads_copying(&target, &[ReadInterface { methods }], 0)
		.map(Argument::Reference)
}

pub(in crate::session::managed) fn authenticate_peer<'a, P: Tasks + Deadline + Clone + 'static>(
	owner: &Rc<State<P>>,
	call: &mut Call<'_>,
	input: Invocation<'_>,
	metadata: &'a MetadataRecord,
	origin: &super::super::InboxOrigin,
	sender: &glowcap::Session,
) -> Result<(&'a workspace::Direct, PeerRoute, Peer)> {
	super::super::retained::authorize(input, &owner.writer.root()?)?;
	let callback = peer_callback(input)?;
	let selected = selected_inbox(callback)?;
	let (original, installed) = origin
		.installed()
		.ok_or_else(|| refuse("original direct inbox required"))?;
	if !origin.is_open()
		|| *original != inbox::selection(selected)?
		|| !matches!(&selected.args[1], Argument::Reference(r) if r == installed)
	{
		return Err(refuse("original direct callback required"));
	}
	inbox::invoke_from(call, selected, origin.source())?;
	let (inbox, access) = reciprocal(callback, metadata)?;
	let row = direct(metadata, access)?;
	let peer = Peer::of(row).ok_or_else(|| refuse("introduced direct peer required"))?;
	let facet = records::Field::Retained(route_location(metadata, access)?).resolve(call, input)?;
	let exporter = super::connection::exporter(&owner.writer.host, call, &facet)?;
	if !sender.is_open() || !exporter.is_some_and(|peer| peer.is_open() && peer.same_session(sender)) {
		return Err(refuse("direct continuation requires its live reciprocal peer"));
	}
	Ok((row, PeerRoute { access, inbox }, peer))
}

fn receive_update<P: Tasks + Deadline + Clone + 'static>(
	owner: &Rc<State<P>>,
	call: &mut Call<'_>,
	input: Invocation<'_>,
) -> Result<Argument> {
	use super::super::continuation::{PeerUpdate, Received, take_peer_update};
	use rooms_application::content::session::records::continuation::{Credential, Key};
	super::super::retained::authorize(input, &owner.writer.root()?)?;
	let [_, _, _, Argument::Integer(number)] = input.args else {
		return Err(refuse("direct continuation requires an installed callback"));
	};
	let Received { origin, sender, update } = take_peer_update(&owner.writer, *number, &call.source()?)?;
	let metadata = records::metadata(input)?;
	let (row, route, peer) = authenticate_peer(owner, call, input, &metadata, &origin, &sender)?;
	let offer = match update {
		PeerUpdate::Offer(offer) => offer,
		PeerUpdate::Retire(turn) => {
			let mut record = records::decode(input)?;
			if record
				.continuations
				.retire_offer(&turn, &peer, route)
				.map_err(super::super::continuation::failed)?
			{
				records::replace(call, input, &mut record)?;
			}
			return Ok(Argument::Void);
		}
	};
	let posting_grant =
		|line: &rooms_application::content::session::outgoing::Origin| line.posting_grant(offer.prompt, &row.id, route);
	let grant = records::provenance(input)?
		.outgoing
		.as_slice()
		.iter()
		.find_map(posting_grant)
		.or_else(|| {
			// The receiver can open a question while the author's send is
			// still waiting for its receipt.
			metadata.effects.as_slice().iter().find_map(|receipt| {
				if receipt.disposition != custody::Disposition::Held
					|| !matches!(
						receipt.outcome,
						custody::Outcome::Unresolved | custody::Outcome::Unknown { .. }
					) {
					return None;
				}
				let update = receipt.outgoing.as_ref().filter(|update| !update.existing)?;
				posting_grant(&update.origin)
			})
		})
		.ok_or_else(|| refuse("original direct prompt is absent"))?;
	let mut record = records::decode(input)?;
	let now = (owner.wall_clock)(&owner.platform).map_err(|_| refuse("direct continuation clock unavailable"))?;
	let inserted = record
		.continuations
		.insert_if_new(
			Key::new(offer.turn, grant),
			peer,
			route,
			row.id.clone(),
			Credential {
				generation: core::num::NonZeroU64::MIN,
				secret: offer.secret,
			},
			now,
		)
		.map_err(super::super::continuation::failed)?;
	if inserted {
		records::replace(call, input, &mut record)?;
	}
	Ok(Argument::Void)
}
