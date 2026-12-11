//! Preview one bounded search result and erase exactly the confirmed rooms.
use super::{Shared, State, Value, authority, faces, history, irc, operator, page, retire_forgotten, rooms, verbs};
use glowcap::Argument;
use rooms_application::server::rooms::RoomKey;
use rooms_application::{
	room::ArgumentView,
	server::operations::operator::{
		MAX_PAGE,
		inventory::stewardship_search_text,
		view::{ForgetPreview, ForgetRoom},
	},
};
use sha2::{Digest, Sha256};

#[derive(PartialEq, serde::Serialize)]
struct RoomGeneration {
	#[serde(serialize_with = "serialize_room_key")]
	key: RoomKey,
	live_entry: Option<String>,
	room_link: u64,
	steward: u64,
	manager: u64,
	managed: Option<u64>,
}

impl RoomGeneration {
	fn current(state: &State, name: &str) -> Result<Option<Self>, String> {
		if irc::authority::named(state, name).is_some() {
			return Ok(None);
		}
		let records = &state.authority;
		let owned = records.owned_name(name);
		let durable = rooms::durable_key(owned.unwrap_or(name));
		let public = RoomKey::public(name);
		let (key, live_entry) = if let Some(live) = state.rooms.face_by_key(&public) {
			// A public room and a recovery key can share the same text.
			// Authority records under that text cannot distinguish them.
			if public != durable && (owned.is_some() || state.rooms.face_by_key(&durable).is_some()) {
				return Err("A matching room has an ambiguous authority name. Refine your search.".into());
			}
			(public, Some(live.entry_id.into()))
		} else {
			let live_entry = state.rooms.face_by_key(&durable).map(|room| room.entry_id.into());
			if live_entry.is_none() && owned.is_none() {
				return Ok(None);
			}
			(durable, live_entry)
		};
		Ok(Some(Self {
			key,
			live_entry,
			room_link: records.room_link_generation(name),
			steward: records.steward_generation(name),
			manager: records.manager_generation(name),
			managed: records.managed_room(name).map(|room| room.generation),
		}))
	}
}

fn serialize_room_key<S: serde::Serializer>(key: &RoomKey, serializer: S) -> Result<S::Ok, S::Error> {
	serializer.serialize_str(key.as_str())
}

#[derive(serde::Serialize)]
struct SelectedRoom {
	name: String,
	label: String,
	generation: RoomGeneration,
}

fn select(state: &State, query: &str) -> Result<Vec<SelectedRoom>, String> {
	let words = page::words(query);
	let mut selected = Vec::new();
	for row in faces::stewardship_candidates(&state.rooms, &state.authority, |_, _| None) {
		if !page::matches(&stewardship_search_text(&row), &words) {
			continue;
		}
		let Some(generation) = RoomGeneration::current(state, &row.name)? else {
			continue;
		};
		if selected.len() == MAX_PAGE as usize {
			return Err(format!("Narrow your search to {MAX_PAGE} rooms or fewer."));
		}
		selected.push(SelectedRoom {
			generation,
			name: row.name,
			label: row.label,
		});
	}
	selected.sort_by_cached_key(|room| faces::stewardship_order(&room.name, &room.label));
	Ok(selected)
}

fn selection(state: &State, query: &str, rooms: &[SelectedRoom]) -> Result<String, String> {
	let directory = state.host.designator().map_err(|error| error.to_string())?;
	let bytes = serde_json::to_vec(&(directory, query, rooms)).map_err(|error| error.to_string())?;
	Ok(rooms_application::fields::lower_hex(&Sha256::digest(bytes)))
}

pub(super) fn preview(state: &State, values: &[Value<'_>]) -> Result<Argument, String> {
	let [query] = values else {
		return Err("operatorPreviewForgetRooms takes a room search".into());
	};
	let query = checked_query(query)?;
	let rooms = select(state, query)?;
	let preview = ForgetPreview {
		selection: selection(state, query, &rooms)?,
		rooms: rooms
			.into_iter()
			.map(|room| ForgetRoom {
				name: room.name,
				label: room.label,
			})
			.collect(),
	};
	Ok(serde_json::to_string(&preview)
		.map_err(|error| error.to_string())?
		.into())
}

pub(super) fn execute(shared: &Shared, values: &[Value<'_>]) -> Result<Argument, String> {
	let [query, confirmed] = values else {
		return Err("operatorForgetMatchingRooms takes a search and its preview".into());
	};
	let query = checked_query(query)?.to_owned();
	let confirmed = confirmed
		.text()
		.filter(|text| operator::forget_selection(text))
		.ok_or("Review the matching rooms before confirming.")?
		.to_owned();
	let state = shared.borrow();
	let shared = shared.clone();
	state.operations.later(&state, verbs::FORGET_MATCHING_ROOMS, move |_| {
		Box::pin(async move {
			let rooms = {
				let state = shared.borrow();
				let rooms = select(&state, &query)?;
				if selection(&state, &query, &rooms)? != confirmed {
					return Err("The matching rooms changed. Review them again before forgetting them.".into());
				}
				rooms
			};
			let mut retired = 0;
			let total = rooms.len() as i64;
			let mut refused = String::new();
			let _notices = super::batch::Notices::hold(&shared);
			for room in rooms {
				if let Err(error) = forget(&shared, room).await {
					refused = error;
					break;
				}
				retired += 1;
			}
			Ok(Argument::List(vec![
				retired.into(),
				(total - retired).into(),
				refused.into(),
			]))
		})
	})
}

fn checked_query<'a>(value: &'a Value<'_>) -> Result<&'a str, String> {
	value
		.text()
		.filter(|query| operator::forget_query(query))
		.ok_or_else(|| "Enter a room search within the search length limit.".into())
}

async fn forget(shared: &Shared, room: SelectedRoom) -> Result<(), String> {
	let name = room.name.clone();
	let prepare = move |state: &State| {
		if RoomGeneration::current(state, &room.name)?.as_ref() != Some(&room.generation) {
			return Err("A room changed after confirmation. Review the remaining rooms again.".into());
		}
		Ok((state.authority.with_room_forgotten(&room.name)?, room.generation.key))
	};
	let reply = {
		let state = shared.borrow();
		authority::queue::request_forget(
			&state,
			verbs::FORGET_ROOM,
			history::reserve_worker(&state)?,
			prepare,
			retire_forgotten(name),
		)
	};
	reply.await.map(|_| ())
}
