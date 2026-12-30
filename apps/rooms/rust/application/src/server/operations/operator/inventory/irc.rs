//! IRC publications and their retained membership inboxes in the operator's
//! shared inventory. Acts keep publication and membership incarnations.
use super::*;
use crate::server::operations::faces::StewardshipRow;
pub struct Member<C> {
	pub id: u64,
	pub connection: C,
	/// None for a member who watches.
	pub nick: Option<String>,
	pub state: String,
}
pub struct Face<C> {
	pub stewardship: StewardshipRow,
	pub steward_token: Option<String>,
	pub origin: String,
	pub members: Vec<Member<C>>,
}
impl<C: Copy + Ord, R: Clone> View<'_, C, R> {
	pub(super) fn irc_sources(&self, category: Category) -> Vec<Source<Row, Act>> {
		let mut out = Vec::new();
		for bridge in &self.irc {
			let id = &bridge.stewardship.name;
			let name = &bridge.stewardship.label;
			match category {
				Category::Stewardships => out.push(Source {
					key: shown_key(&bridge.stewardship.name, &bridge.stewardship.label, "1"),
					text: search_text(&[id, name, "listed"]),
					row: Row::Stewardship(bridge.stewardship.clone()),
					retire: bridge.steward_token.as_ref().map(|token| Act::RevokeIrcSteward {
						publication: id.clone(),
						token: token.clone(),
					}),
				}),
				Category::Rooms => {
					let mut parts = alloc::vec![id.as_str(), name.as_str(), "irc", bridge.origin.as_str()];
					parts.extend(bridge.members.iter().filter_map(|member| member.nick.as_deref()));
					out.push(Source {
						key: room_key('2', name, id),
						text: search_text(&parts),
						retire: Some(Act::RemoveIrc(id.clone())),
						row: Row::Room {
							id: id.clone(),
							kind: RoomKind::Irc,
							name: name.clone(),
							origin: bridge.origin.clone(),
							proof: "bridge",
							retained: Some(bridge.members.len() as u64),
							members_more: bridge.members.len() > MAX_MEMBERS_PER_ROOM,
							members: bridge
								.members
								.iter()
								.take(MAX_MEMBERS_PER_ROOM)
								.map(|member| {
									(
										member.nick.clone().unwrap_or_default(),
										self.session_id(member.connection).unwrap_or("").into(),
										member.state.clone(),
									)
								})
								.collect(),
						},
					});
				}
				_ => {}
			}
		}
		out
	}
}
