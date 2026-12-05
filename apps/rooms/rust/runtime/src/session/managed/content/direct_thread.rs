//! The direct inbox serves a watch only while its exact route is selected.
use super::*;
use glowcap::loam::{Delivery, ReadInterface, ReadMethod};
use rooms_application::direct::standing::{PUBLISH, READ, READER, WITHDRAW};
use std::rc::Rc;

pub(in crate::session::managed) const OWN: &str = "own-direct-thread";

type Inbox = custody::FieldKey<custody::DirectInbox>;
type Route = custody::FieldKey<custody::DirectAccess>;

fn selected_inbox(input: Invocation<'_>) -> Result<Invocation<'_>> {
	let [_, _, Argument::Reference(_)] = input.args else {
		return Err(refuse("a direct thread read requires the owner and installed callback"));
	};
	Ok(Invocation {
		args: &input.args[1..3],
		..input
	})
}

fn route<'a>(verb: &str, args: &'a [Argument]) -> Result<(Route, Option<&'a str>)> {
	let (value, link) = match args {
		[value] if verb == READER => (value, None),
		[value, Argument::String(link)]
			if matches!(verb, PUBLISH | WITHDRAW) && rooms_application::room::subject::link_shaped(link) =>
		{
			(value, Some(link.as_str()))
		}
		_ => {
			return Err(refuse(
				"a direct thread operation requires its exact route and a bounded watch link",
			));
		}
	};
	let coordinate = custody::Coordinate::decode(text(value)?).map_err(|_| refuse("invalid direct route"))?;
	if coordinate.role != custody::Role::DirectAccess {
		return Err(refuse("a direct thread operation requires DirectAccess custody"));
	}
	Ok((coordinate.key.retag(), link))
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
		.ok_or_else(|| refuse("the direct thread route is no longer installed"))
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

pub(super) fn requirement(input: Invocation<'_>, root: &Ref) -> Result<Requirement> {
	if input.verb == OWN {
		super::super::retained::authorize(input, root)?;
		inbox::selection(selected_inbox(input)?)?;
	} else {
		let (route, _) = route(input.verb, input.args)?;
		if input.delivery == Delivery::Forwarding {
			direct(&records::metadata(input)?, route)?;
		}
	}
	let key = if matches!(input.verb, PUBLISH | WITHDRAW) {
		Permission::InteractWorkspace
	} else {
		Permission::ObserveWorkspace
	};
	Requirement::new(&[key.key()], &[])
}

pub(super) fn references(input: Invocation<'_>, root: &Ref, record: &MetadataRecord) -> Result<Vec<ReferenceRequest>> {
	if input.verb == OWN {
		super::super::retained::authorize(input, root)?;
		return inbox::references(selected_inbox(input)?, record);
	}
	let (route, _) = route(input.verb, input.args)?;
	direct(record, route)?;
	if matches!(input.verb, PUBLISH | WITHDRAW) || input.delivery == Delivery::Forwarding {
		return Ok(Vec::new());
	}
	let location = route_location(record, route)?;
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
	if input.verb == OWN {
		super::super::retained::authorize(input, &owner.writer.root()?)?;
		inbox::invoke(call, selected_inbox(input)?)?;
		let (inbox, route) = reciprocal(input, &records::metadata(input)?)?;
		return owner.memberships.direct_thread(inbox, route);
	}
	let (route, link) = route(input.verb, input.args)?;
	let record = records::metadata(input)?;
	let direct = direct(&record, route)?;
	let inbox = direct
		.inbox
		.ok_or_else(|| refuse("the direct thread inbox is not installed"))?;
	if matches!(input.verb, PUBLISH | WITHDRAW) {
		let link = link.ok_or_else(|| refuse("the direct thread watch is absent"))?;
		owner
			.memberships
			.publish_direct_thread(inbox, route, link, input.verb == PUBLISH)?;
		return Ok(Argument::Void);
	}
	let target = records::Field::Retained(route_location(&record, route)?).resolve(call, input)?;
	let methods = [ReadMethod {
		verb: READ,
		results: &[],
	}];
	call.disclose_reads_copying(&target, &[ReadInterface { methods: &methods }], 0)
		.map(Argument::Reference)
}
