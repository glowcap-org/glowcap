//! Shared consumers parse the domain protocol after managed callback admission.
//! Event custody retains the original source, files, offers and direct line owner.
use super::{Activity, Event, History, Origin, PreparedEvent};
use crate::session::managed::{
	LineMemory, LineReceiver, LineResize, MembershipEvent, MembershipReceiver, MembershipTarget,
};
use glowcap::{Argument, Ref};
use rooms_application::room::line::Posted;
use rooms_application::{
	archive::Filing,
	content::session::{custody, workspace::InboxSelection},
	direct,
	directory::registration,
	failure::{Failure, FailureCode},
	room::{
		attachment::Attachment,
		carries::Carried,
		inbox::{self, read_with_author},
		line::{LineChange, Proposal},
		mentions::Mentions,
		message::LineId,
	},
};
use rooms_glowcap::client::{Deadline, Tasks};
use rooms_glowcap::{
	Value,
	client::direct::received_line::{self, Changes},
};
use serde_json::{Value as Json, json};
use std::rc::{Rc, Weak};

pub(super) fn receiver<P: Tasks + Deadline + Clone + 'static>(
	target: MembershipTarget,
	owner: Weak<crate::session::managed::State<P>>,
	events: Weak<Activity<P>>,
	lines: Rc<LineReceiver<P>>,
) -> MembershipReceiver {
	// The numbers this conversation's peer has sent, held while it listens.
	let mut heard = direct::numbers::Heard::default();
	// This receiver belongs to one membership. Keep the room's choice on
	// each presence notice so it survives the loss of older journal entries.
	let mut presence_moments = false;
	Box::new(move |event| match event {
		MembershipEvent::DirectorySnapshot { snapshot, origin } => {
			events.upgrade().ok_or("Session activity has closed")?.push(Event {
				history: History::None.into(),
				data: envelope(
					&target,
					json!({"kind":"discoverySnapshot","snapshot":snapshot}),
					Mentions::default(),
				),
				origin: origin.clone().into(),
				files: Vec::new(),
				incoming: None,
				line: None,
				charge: None,
			})?;
			Ok(Argument::Void)
		}
		MembershipEvent::DirectoryChanged { event, origin } => {
			events.upgrade().ok_or("Session activity has closed")?.push(Event {
				history: History::None.into(),
				data: envelope(
					&target,
					json!({"kind":"discoveryChanged","event":event}),
					Mentions::default(),
				),
				origin: origin.clone().into(),
				files: Vec::new(),
				incoming: None,
				line: None,
				charge: None,
			})?;
			Ok(Argument::Void)
		}
		MembershipEvent::Notification {
			arguments,
			delivering,
			origin,
		} => {
			let values = rooms_glowcap::values(arguments).collect::<Vec<_>>();
			let mut files = Vec::new();
			let mut recorded = None;
			let mut mentions = Mentions::default();
			let mut said_by: Origin = origin.clone().into();
			let mut advertised_presence_moments = None;
			let notice = match &target {
				MembershipTarget::Discovery(_) => return Err("discovery needs its observation consumer".into()),
				MembershipTarget::Directory(_) => {
					match registration::notice("notify", |at| arguments.get(at).map(Value))
						.map_err(|e| e.to_string())?
					{
						Some(registration::Notice::Registered { nick, id }) => {
							// The transport this directory is reached over, read from
							// the session the notice arrived on. The notice waited for
							// its admission, so that session may have closed since,
							// and a closed one leaves the route unsaid.
							let transport = match delivering.as_ref().map(|session| session.transport_name()) {
								None => None,
								Some(Ok(transport)) => Some(transport),
								Some(Err(error)) if error.kind() == glowcap::ErrorKind::Closed => None,
								Some(Err(error)) => return Err(error.to_string()),
							};
							json!({"kind":"registered", "nick":nick, "registration":id.as_str(), "transport":transport})
						}
						Some(registration::Notice::Event(event)) => {
							if event.kind == registration::Kind::MintInboxFor {
								crate::session::managed::introductions::accept(&owner, origin, &event)
									.map_err(|e| e.to_string())?;
							}
							json!({"kind":match event.kind {
						registration::Kind::MintInboxFor => rooms_application::protocol_data::MINT_INBOX_FOR,
						registration::Kind::DirectRequested => rooms_application::protocol_data::DIRECT_REQUESTED,
					}, "peer":event.peer, "registration":event.registration.as_str(), "opening":event.opening})
						}
						None => return Ok(Argument::Void),
					}
				}
				MembershipTarget::Room(_) => match read_with_author("notify", &values).map_err(|e| e.to_string())? {
					(inbox::Notice::Line(line), room_author) => {
						// The callback's installed nickname is the one its room seat
						// answers to, and a changed name replaces the callback. A
						// watcher is nobody a line can mention.
						let own = origin
							.installed()
							.and_then(|(selection, _)| match selection {
								InboxSelection::Room { nickname, .. } => nickname.text().text().as_str(),
								_ => None,
							})
							.filter(|nick| !nick.is_empty());
						mentions = Mentions::of_line(line.from, line.text, own);
						// A thread's lines are recorded like any other, with their place,
						// so a replay files each one where it belongs.
						let filing = Filing {
							place: line.place(),
							act: line.act().cloned().map(Box::new),
							number: None,
						};
						recorded = line.marker.and_then(|marker| {
							super::super::recording::record(
								&owner,
								origin,
								&super::super::recording::Line {
									from: line.from,
									text: line.text,
									previews: &line.previews,
									links: &line.links,
									filing: &filing,
									id: marker.id,
									change: marker.kind,
									system: line.from == inbox::ROOM,
								},
								&line.attachments,
							)
						});
						let metadata = match &line.metadata {
							Some(inbox::metadata::Metadata::Presence(value)) if presence_moments => {
								json!({"presence":value, "presenceMoment":true})
							}
							Some(inbox::metadata::Metadata::Presence(value)) => json!({"presence":value}),
							Some(inbox::metadata::Metadata::Facts(value)) => {
								if let Some(carries) = value.carries {
									advertised_presence_moments = Some(carries.presence_moments);
								}
								json!({"facts":value})
							}
							Some(inbox::metadata::Metadata::Operation(value)) => json!({"operation":value}),
							Some(inbox::metadata::Metadata::Receipt(value)) => json!({"receipt":value.to_string()}),
							None => json!(null),
						};
						let (place, act) = (line.place().encode(), line.act().cloned());
						files = line.attachments.into_vec();
						let mut notice = json!({"kind":"line", "from":line.from, "text":line.text,
							"marker":line.marker.map(|marker| json!({"id":marker.id.get(), "change":marker.kind.event_change()})),
							"metadata":metadata,
							"previewUrls":line.previews.urls(), "links":line.links,
							"place":place, "act":act});
						if let Some(author) = room_author {
							notice["roomAuthor"] = json!(author);
						}
						notice
					}
					(inbox::Notice::Ended(reason), _) => {
						// A reason with no code of its own is a removal.
						let ended = Failure::parse(reason).unwrap_or(Failure {
							code: FailureCode::NotRoomMember,
							detail: reason,
						});
						if let Some((InboxSelection::Room { id, inbox, .. }, _)) = origin.installed() {
							said_by = Origin::Ended {
								source: origin.source().clone(),
								room: id.clone(),
								inbox: *inbox,
							};
							if let Some(owner) = owner.upgrade() {
								owner.memberships.room_ended(*inbox);
							}
						}
						json!({"kind":"ended","reason":ended.code.line(ended.detail)})
					}
					(inbox::Notice::ThreadPublicationsChanged, _) => json!({"kind":"threadPublicationsChanged"}),
					(inbox::Notice::AuthorPresenceChanged, _) => {
						json!({"kind": rooms_application::room::author::PRESENCE_CHANGED})
					}
					(inbox::Notice::Typing { name, on }, _) => json!({"kind":"typing", "name":name, "on":on}),
					(inbox::Notice::Policy(policy), _) => json!({"kind":"policy", "policy":policy}),
					(inbox::Notice::Occupancy { listed, claimable }, _) => {
						json!({"kind":"occupancy", "listed":listed, "claimable":claimable})
					}
					(inbox::Notice::Authority { kind, token, claimable }, _) => {
						json!({"kind":"authority", "authority":kind.wire(), "token":token, "claimable":claimable})
					}
				},
				MembershipTarget::Direct(_) => return Err("direct notification needs its protocol consumer".into()),
			};
			events.upgrade().ok_or("Session activity has closed")?.push(Event {
				history: recorded.map_or(History::None, History::Recorded).into(),
				data: envelope(&target, notice, mentions),
				origin: said_by,
				files,
				incoming: None,
				line: None,
				charge: None,
			})?;
			if let Some(advertised) = advertised_presence_moments {
				presence_moments = advertised;
			}
			Ok(Argument::Void)
		}
		MembershipEvent::Direct {
			verb,
			arguments,
			delivering: _,
			origin,
		} => {
			let origin = origin.clone();
			let mut fields = [Value(&Argument::Void); direct::MAX_ARGUMENTS];
			for (field, argument) in fields.iter_mut().zip(arguments) {
				*field = Value(argument);
			}
			let notice =
				direct::read(verb, &fields[..arguments.len().min(direct::MAX_ARGUMENTS)]).map_err(|e| e.to_string())?;
			// Managed forwarding can deliver this callback in a local turn. The
			// reciprocal capability still names its actual exporter; a nickname
			// lookup or the directory connection cannot identify that channel.
			let reply = match &notice {
				direct::Notice::Ready(reference) => Some(reference),
				direct::Notice::Message { reply, .. } => reply.as_ref(),
				_ => None,
			};
			let session = match (reply, owner.upgrade()) {
				(Some(reference), Some(owner)) => owner
					.writer
					.host
					.reference_session(reference)
					.map_err(|error| error.to_string())?,
				_ => None,
			};
			if let Some(session) = session
				&& let Some((rooms_application::content::session::workspace::InboxSelection::Direct { peer, .. }, _)) =
					origin.installed()
			{
				glowcap::annotate_session(&session, peer.text().as_str());
			}
			let mut files = Vec::new();
			let mut incoming = None;
			let mut retained = None;
			let mut answer = Argument::Void;
			let mut recorded = None;
			let mut heard_number = None;
			let data = match notice {
				direct::Notice::Message {
					text,
					reply,
					previews,
					links,
					place,
					act,
					number,
					attachments,
				} => {
					let MembershipTarget::Direct(id) = &target else {
						return Err("direct target required".into());
					};
					// A line that repeats a number its peer sent is refused before it
					// has any effect.
					heard.check(number).map_err(|e| e.to_string())?;
					heard_number = number;
					let carried = Carried {
						previews,
						links,
						place,
						act,
						number,
					};
					let bytes = line_bytes::<P>(id, attachments.iter()) + carried.retained_bytes();
					let line = lines
						.receive(origin.clone(), bytes, |line, memory| {
							received_line::behavior(
								line,
								id.clone(),
								attachments.clone(),
								Posted::of(!carried.links.is_empty(), text),
								|| true,
								LineChanges {
									owner: owner.clone(),
									events: events.clone(),
									target: target.clone(),
									origin: origin.clone(),
									memory,
									carried: carried.clone(),
								},
							)
						})
						.map_err(|e| e.to_string())?;
					let marker = line.id().get();
					let from = origin
						.installed()
						.and_then(|(selection, _)| match selection {
							rooms_application::content::session::workspace::InboxSelection::Direct { peer, .. } => {
								peer.text().as_str()
							}
							_ => None,
						})
						.unwrap_or("");
					recorded = super::super::recording::record(
						&owner,
						&origin,
						&super::super::recording::Line {
							from,
							text,
							previews: &carried.previews,
							links: &carried.links,
							filing: &filing(&carried),
							id: line.id(),
							change: rooms_application::room::message::ChangeKind::Said,
							system: false,
						},
						&attachments,
					);
					answer = line.reference().clone().into();
					retained = Some(Rc::new(line));
					incoming = reply.map(|reference| super::Incoming::Hand(custody::Role::DirectAccess, reference));
					files = attachments;
					json!({"kind":"line", "text":text, "marker":{"id":marker, "change":"said"},
						"previewUrls":carried.previews.urls(), "links":carried.links,
						"author":"peer", "number":number.map(LineId::get), "place":place.encode(), "act":carried.act})
				}
				direct::Notice::Typing(on) => json!({"kind":"typing", "on":on}),
				direct::Notice::Ready(reference) => {
					crate::session::managed::introductions::route(&owner, &origin, &reference)
						.map_err(|e| e.to_string())?;
					json!({"kind":"ready"})
				}
				direct::Notice::HandRoom { label, room } => {
					incoming = Some(super::Incoming::Hand(custody::Role::RoomAccess, room));
					json!({"kind":"handRoom", "label":label})
				}
				direct::Notice::OfferRoom { label, link } => {
					incoming = Some(super::Incoming::offer(custody::Role::RoomAccess, link)?);
					json!({"kind":"offerRoom", "label":label})
				}
				direct::Notice::HandArchive {
					directory,
					kind,
					conversation,
					archive,
				} => {
					incoming = Some(super::Incoming::Hand(custody::Role::ArchiveAccess, archive));
					json!({"kind":"handArchive", "directory":directory, "scope":kind.wire(), "conversation":conversation})
				}
				direct::Notice::OfferArchive {
					directory,
					kind,
					conversation,
					link,
				} => {
					incoming = Some(super::Incoming::offer(custody::Role::ArchiveAccess, link)?);
					json!({"kind":"offerArchive", "directory":directory, "scope":kind.wire(), "conversation":conversation})
				}
			};
			let activity = events.upgrade().ok_or("Session activity has closed")?;
			let rollback = retained.clone();
			if let Err(error) = activity.push(Event {
				history: recorded.map_or(History::None, History::Recorded).into(),
				data: envelope(&target, data, Mentions::default()),
				origin: origin.clone().into(),
				files,
				incoming,
				line: retained,
				charge: None,
			}) {
				if let Some(line) = rollback {
					line.retire();
				}
				return Err(error);
			}
			// The line is delivered, so its number is heard.
			heard.keep(heard_number);
			Ok(answer)
		}
	})
}
/// What a direct line files under in the archive, including its composer.
fn filing(carried: &Carried) -> Filing {
	Filing {
		place: carried.place,
		act: carried.act.clone().map(Box::new),
		number: carried.number,
	}
}
/// Every projected event carries `mentions` beside `target` and `notice`, so a
/// consumer reads one shape. Only a line addressed to this member or the room
/// reports a true fact.
fn envelope(target: &MembershipTarget, notice: Json, mentions: Mentions) -> String {
	let (kind, id) = match target {
		MembershipTarget::Discovery(id) => ("discovery", id),
		MembershipTarget::Directory(id) => ("directory", id),
		MembershipTarget::Room(id) => ("room", id),
		MembershipTarget::Direct(id) => ("direct", id),
	};
	json!({"target":{"kind":kind,"id":id},"notice":notice,"mentions":mentions}).to_string()
}
fn line_bytes<'a, P: Tasks + Deadline + Clone + 'static>(
	id: &str,
	files: impl Iterator<Item = &'a Attachment<Ref>>,
) -> usize {
	2 * id.len()
		+ size_of::<LineChanges<P>>()
		+ size_of::<rooms_application::room::line::Line<Attachment<Ref>>>()
		+ files
			.map(|file| size_of::<Attachment<Ref>>() + file.description.retained_bytes())
			.sum::<usize>()
}
struct LineChanges<P: Tasks + Deadline + Clone + 'static> {
	owner: Weak<crate::session::managed::State<P>>,
	events: Weak<Activity<P>>,
	target: MembershipTarget,
	origin: crate::session::managed::InboxOrigin,
	memory: LineMemory,
	/// What the line carries now.
	carried: Carried,
}
impl<P: Tasks + Deadline + Clone + 'static> Changes for LineChanges<P> {
	type Reservation = (LineResize, PreparedEvent<P>, Carried);
	fn reserve(&mut self, proposal: Proposal<'_, Attachment<Ref>>) -> Result<Self::Reservation, String> {
		let MembershipTarget::Direct(id) = &self.target else {
			unreachable!("direct line")
		};
		let carried = self.carried.changed(proposal.kind, proposal.text);
		let memory = self
			.memory
			.prepare(line_bytes::<P>(id, proposal.files()) + proposal.from.len() + carried.retained_bytes())
			.map_err(|e| e.to_string())?;
		let event = Event {
			history: if self.origin.recording_destination().is_some() {
				History::Reserved
			} else {
				History::None
			}
			.into(),
			data: envelope(
				&self.target,
				json!({"kind":"line", "text":proposal.text,
			"marker":{"id":proposal.id.get(),"change":proposal.kind.event_change()},
			"previewUrls":carried.previews.urls(), "links":carried.links,
			"author":"peer", "number":carried.number.map(LineId::get), "place":carried.place.encode()}),
				Mentions::default(),
			),
			origin: self.origin.clone().into(),
			files: proposal.files().cloned().collect(),
			incoming: None,
			line: None,
			charge: None,
		};
		let activity = self.events.upgrade().ok_or("Session activity has closed")?;
		Ok((memory, activity.prepare(event, false)?, carried))
	}
	fn commit(&mut self, (memory, event, carried): Self::Reservation, change: LineChange<'_, '_, Attachment<Ref>>) {
		memory.commit();
		self.carried = carried;
		let from = self
			.origin
			.installed()
			.and_then(|(selection, _)| match selection {
				rooms_application::content::session::workspace::InboxSelection::Direct { peer, .. } => {
					peer.text().as_str()
				}
				_ => None,
			})
			.unwrap_or("");
		let history = super::super::recording::record(
			&self.owner,
			&self.origin,
			&super::super::recording::Line {
				from,
				text: change.text,
				previews: &self.carried.previews,
				links: &self.carried.links,
				filing: &filing(&self.carried),
				id: change.id,
				change: change.kind,
				system: false,
			},
			&event.event.files,
		);
		*event.event.history.borrow_mut() = history.map_or(History::None, History::Recorded);
		if change.kind == rooms_application::room::message::ChangeKind::Withdrawn {
			event.activity.withdraw(change.id.get());
		}
		event.commit();
	}
}
