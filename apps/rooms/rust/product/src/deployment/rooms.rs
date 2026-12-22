//! A room is selected under the home directory. An existing membership is
//! authoritative only after the seat answers for that exact room.
use super::{actions::Management, *};
use rooms_application::content::session::custody::{RoomInbox, RoomSeat};
use rooms_glowcap::client::{Error, workspace::Snapshot};
use std::collections::BTreeMap;
pub(super) async fn send(w: &Space, base: u64, name: &str, args: &[String]) -> Result<Command<HostPlatform>> {
	let op = operation()?;
	let cmd = w.prepare_command(&op, base, name, args).await?;
	let mut status = cmd.submit().await?;
	if matches!(status, EffectStatus::Pending) {
		status = cmd.receive().await?;
	}
	if !matches!(status, EffectStatus::Committed) {
		return Err(format!("{name} {} (operation {op})", status.wire()).into());
	}
	Ok(cmd)
}
fn mapping(role: Role, result: &Value, destination: Coordinate) -> Result<ResultImport> {
	Ok(ResultImport {
		result: Coordinate {
			role,
			key: serde_json::from_value(result.clone())?,
		},
		destination,
	})
}
fn invited(id: &str, d: &workspace::Directory, name: &str) -> Result<workspace::Room> {
	Ok(workspace::Room::invited(
		serde_json::from_value(json!(id))?,
		d.id.clone(),
		serde_json::from_value(json!(name))?,
		key()?,
		Some(key()?),
	))
}
async fn manage(root: &Path, w: &Space, desired: &Room, snap: Snapshot) -> Result<workspace::Id> {
	let d = home(&snap.intent)?;
	let name = &desired.name;
	let existing = room(&snap.intent, name)?;
	let dir = d.id.text().as_str().ok_or("invalid home")?;
	let cmd = if let Some(r) = existing {
		if r.control.is_some() {
			return Err("room management changed".into());
		}
		let op = snap
			.intent
			.operators
			.as_slice()
			.first()
			.ok_or("manager recovery needs directory operator")?;
		let mut witness = json!(r);
		witness.as_object_mut().ok_or("invalid room")?.retain(|k, v| {
			!v.is_null()
				&& matches!(
					k.as_str(),
					"id" | "directory" | "source" | "seat" | "access" | "accepted" | "publicEntry" | "publication"
				)
		});
		send(
			w,
			snap.revision,
			"recoverRoomManager",
			&[serde_json::to_string(op)?, witness.to_string()],
		)
		.await?
	} else {
		creation::open(root, w, snap.revision, dir, desired).await?
	};
	let result: Value = serde_json::from_str(&cmd.result_text().await?)?;
	let control = key()?;
	let mut fields = vec![mapping(
		Role::RoomControl,
		&result["control"],
		Coordinate::new(Role::RoomControl, control),
	)?];
	let mut created = invited(cmd.operation(), d, name)?;
	let source = if existing.is_none() {
		created.control = Some(control);
		fields.push(mapping(
			Role::RoomAccess,
			&result["room"],
			created.entrance().ok_or("missing room access")?,
		)?);
		created.source
	} else {
		None
	};
	for _ in 0..4 {
		let mut now = w.snapshot().await?;
		if home(&now.intent)?.id != d.id {
			return Err("home changed".into());
		}
		if let Some(before) = existing {
			let row = now
				.intent
				.conversations
				.as_mut_slice()
				.iter_mut()
				.find_map(|c| match c {
					Conversation::Room(row) if row.id == before.id => Some(row),
					_ => None,
				})
				.ok_or("room changed")?;
			if row.control.is_some()
				|| row.seat != before.seat
				|| row.source != before.source
				|| row.access != before.access
			{
				return Err("room changed during recovery".into());
			}
			row.control = Some(control);
		} else {
			if room(&now.intent, name)?.is_some() {
				return Err("room appeared during creation".into());
			}
			now.intent
				.conversations
				.try_push(Conversation::Room(Box::new(created.clone())))
				.map_err(|_| "workspace full")?;
		}
		let request = cmd.prepare_result_acquisition_with_source(now.revision, &fields, &[], &now.intent, source)?;
		let request = if source.is_some() {
			request.created_room()?
		} else {
			request
		};
		match request.submit().await {
			Err(Error::WorkspaceConflict) => continue,
			result => {
				result?;
				cmd.release().await?;
				return Ok(existing.map_or(created.id, |row| row.id.clone()));
			}
		}
	}
	Err(format!("workspace changed repeatedly, inspect operation {}", cmd.operation()).into())
}

/// Start with the snapshot that selected the room. A pending seat can
/// become ready on a later revision, but a namesake cannot replace it.
async fn seated(w: &Space, name: &str, mut snapshot: Snapshot) -> Result<Snapshot> {
	let expected = room(&snapshot.intent, name)?.map(|row| row.id.clone());
	for attempt in 0..60 {
		if attempt > 0 {
			tokio::time::sleep(Duration::from_millis(250)).await;
			snapshot = w.snapshot().await?;
		}
		if let Some(row) = room(&snapshot.intent, name)? {
			if expected.as_ref().is_some_and(|id| id != &row.id) {
				return Err("room changed while awaiting membership".into());
			}
			if let (Some(inbox), Some(seat)) = (row.inbox, row.seat)
				&& w.room_membership_ready(inbox, seat).await?
			{
				return Ok(snapshot);
			}
		}
	}
	Err(Fault::Said(format!("no confirmed seat in {name}")))
}
async fn ensure_entrance(w: &Space, name: &str, snap: Snapshot) -> Result<()> {
	let row = room(&snap.intent, name)?.ok_or("missing managed room")?;
	if row.control.is_none() {
		return Err("room management changed".into());
	}
	if row.access.is_some() {
		return Ok(());
	}
	let id = row.id.text().as_str().ok_or("invalid room")?;
	let cmd = send(w, snap.revision, "ensureRoomLink", &[id.into()]).await?;
	let result: Value = serde_json::from_str(&cmd.result_text().await?)?;
	let access = key()?;
	let field = mapping(
		Role::RoomAccess,
		&result["room"],
		Coordinate::new(Role::RoomAccess, access),
	)?;
	let mut snap = w.snapshot().await?;
	let current = snap
		.intent
		.conversations
		.as_mut_slice()
		.iter_mut()
		.find_map(|c| match c {
			Conversation::Room(r) if r.id == row.id => Some(r),
			_ => None,
		})
		.ok_or("room changed")?;
	if current.control != row.control || current.entrance() != row.entrance() {
		return Err("room entrance changed".into());
	}
	current.access = Some(access);
	current.accepted = None;
	current.public_entry = None;
	current.reconnect = workspace::Reconnect::Requested;
	cmd.prepare_result_acquisition(snap.revision, &[field], &[], &snap.intent)?
		.submit()
		.await?;
	cmd.release().await?;
	Ok(())
}
pub(super) struct Target {
	link: String,
	pub identity: String,
}
pub(super) async fn observe(
	root: &Path,
	rt: &Runtime,
	w: &Space,
	desired: &Room,
) -> Result<(Option<Target>, Observation)> {
	let name = &desired.name;
	let snap = w.snapshot().await?;
	let d = home(&snap.intent)?;
	let current = room(&snap.intent, name)?;
	if current.is_none_or(|row| row.control.is_none()) {
		let mut source = current.map_or(Management::Create, |r| Management::Recover(r.id.clone()));
		if current.is_none() {
			let listed = w
				.directory_reader(d.id.text().as_str().ok_or("directory")?)
				.await?
				.named_rooms(name)
				.await?;
			let tracked = creation::tracked(root, name)?;
			if !tracked && let Some(op) = d_operator(&snap.intent) {
				let inventory = w
					.operations_reader(op, None)
					.await?
					.operator_snapshot(name, None)
					.await?;
				let exact = inventory
					.rooms
					.as_slice()
					.iter()
					.filter(|r| r.name.text().as_str() == Some(name))
					.count();
				if exact > 1 || exact == 1 && listed.is_empty() {
					return Err(
						"a room already has this name. Restore its original membership or choose another name".into(),
					);
				}
			}
			if !listed.is_empty() && !tracked {
				if listed.len() != 1 {
					return Err(Fault::Said(format!("ambiguous listing for {name}")));
				}
				source = Management::Join(listed[0].id.clone());
			}
		}
		return Ok((
			None,
			Observation::new(
				None,
				vec![Change::Manage {
					policy: desired.policy.clone(),
					source,
				}],
			),
		));
	}
	if let Some(row) = current.filter(|r| r.access.is_none()) {
		return Ok((None, Observation::new(None, vec![Change::Entrance(row.id.clone())])));
	}
	let snap = seated(w, name, snap).await?;
	let row = room(&snap.intent, name)?.ok_or("room disappeared")?;
	if row.control.is_none() {
		return Err("room management changed".into());
	}
	let access = row.access.ok_or("room entrance changed")?;
	let link = w
		.custody_recipe(Coordinate::new(Role::RoomAccess, access))
		.await?
		.ok_or("no durable entrance")?;
	let seat = Coordinate::new(Role::RoomSeat, row.seat.ok_or("missing seat")?);
	let identity = w.room_management_identity(seat).await?;
	let reference = rt.host().enliven(&link).await?;
	let client = Client::new(
		rt.host()
			.reference_session(&reference)?
			.ok_or("no directory connection")?,
		HostPlatform,
	);
	if client.room_manager_identity(&reference).await? != identity {
		return Err("entrance does not match the managed seat".into());
	}
	let policy = RoomPolicy::from_preset(&desired.policy).ok_or("invalid policy")?;
	let current_policy = client.room_policy(&reference).await?;
	let mut changes = vec![];
	if current_policy != policy {
		let current = ["private", "moderated", "open"]
			.into_iter()
			.find(|p| RoomPolicy::from_preset(p) == Some(current_policy))
			.unwrap_or("custom");
		changes.push(Change::Policy {
			from: current.into(),
			to: desired.policy.clone(),
		});
	}
	Ok((
		Some(Target {
			link,
			identity: identity.clone(),
		}),
		Observation::new(Some(identity), changes),
	))
}
pub(super) async fn perform(root: &Path, w: &Space, desired: &Room, observation: &Observation) -> Result<()> {
	let name = &desired.name;
	match &observation.changes[0] {
		Change::Manage { source, .. } => {
			let snap = w.snapshot().await?;
			let d = home(&snap.intent)?;
			let snap = match (source, room(&snap.intent, name)?) {
				(Management::Create, None) => snap,
				(Management::Recover(id), Some(row)) if row.id == *id => snap,
				(Management::Join(publication), None) => {
					let joined = w
						.join_listed_room(
							rooms_glowcap::client::workspace::PublicRoomImport {
								id: serde_json::from_value(json!(operation()?))?,
								directory: d.id.clone(),
								name: serde_json::from_value(json!(name))?,
								publication: publication.clone(),
								source: key()?,
							},
							d.access,
						)
						.await?;
					let joined_snap = seated(w, name, w.snapshot().await?).await?;
					let row = room(&joined_snap.intent, name)?.ok_or("listed room disappeared")?;
					if row.id.text().as_str() != Some(joined.as_str()) || row.publication.as_ref() != Some(publication)
					{
						return Err("listed room changed".into());
					}
					joined_snap
				}
				_ => return Err("room changed".into()),
			};
			let managed = manage(root, w, desired, snap).await?;
			let snap = seated(w, name, w.snapshot().await?).await?;
			let row = room(&snap.intent, name)?.ok_or("managed room disappeared")?;
			if row.id != managed || row.control.is_none() {
				return Err("managed room changed".into());
			}
			ensure_entrance(w, name, snap).await?;
			creation::complete(root, name)?;
		}
		Change::Entrance(id) => {
			let snap = w.snapshot().await?;
			let row = room(&snap.intent, name)?.ok_or("room disappeared")?;
			if row.id != *id {
				return Err("room changed".into());
			}
			ensure_entrance(w, name, snap).await?;
		}
		Change::Policy { .. } => {
			let policy = RoomPolicy::from_preset(&desired.policy).ok_or("invalid policy")?;
			let ready = seated(w, name, w.snapshot().await?).await?;
			let row = room(&ready.intent, name)?.ok_or("room disappeared")?;
			let seat = Coordinate::new(Role::RoomSeat, row.seat.ok_or("missing seat")?);
			let identity = w.room_management_identity(seat).await?;
			if observation.identity.as_ref() != Some(&identity) {
				return Err("room identity changed".into());
			}
			let snapshot = w.snapshot().await?;
			let selected = room(&snapshot.intent, name)?.ok_or("room disappeared")?;
			if selected.id != row.id || selected.control != row.control || selected.seat != row.seat {
				return Err("managed seat changed".into());
			}
			let [a, b, c] = policy.modes();
			let cmd = send(
				w,
				snapshot.revision,
				"setManagedRoomPolicy",
				&[
					row.id.text().as_str().ok_or("invalid room")?.into(),
					a.into(),
					b.into(),
					c.into(),
				],
			)
			.await?;
			cmd.release().await?;
		}
		_ => return Err("invalid room action".into()),
	}
	Ok(())
}
/// During planning, keep only the home room coordinates from the
/// nickname check. The writer always selects a fresh row before a change
/// and on readback, even if another seat in this session was just added.
pub(super) struct Member {
	pub space: Space,
	seats: Option<BTreeMap<String, Seat>>,
}
enum Seat {
	Pending,
	Ambiguous,
	Held(FieldKey<RoomInbox>, FieldKey<RoomSeat>),
}
fn seat_index(intent: &Intent) -> Result<BTreeMap<String, Seat>> {
	let mut index = BTreeMap::new();
	for row in home_rooms(intent)? {
		let Some(name) = row.name.text().as_str() else { continue };
		index
			.entry(name.to_owned())
			.and_modify(|s| *s = Seat::Ambiguous)
			.or_insert_with(|| match (row.inbox, row.seat) {
				(Some(inbox), Some(seat)) => Seat::Held(inbox, seat),
				_ => Seat::Pending,
			});
	}
	Ok(index)
}

impl Member {
	pub fn new(space: Space, intent: &Intent, survey: bool) -> Result<Self> {
		let seats = survey.then(|| seat_index(intent)).transpose()?;
		Ok(Self { space, seats })
	}
	pub async fn missing(&self, name: &str, target: &Target) -> Result<bool> {
		let w = &self.space;
		let confirmed = match &self.seats {
			Some(index) => match index.get(name) {
				None => return Ok(true),
				Some(Seat::Ambiguous) => return Err("ambiguous room on home directory".into()),
				Some(Seat::Held(inbox, seat)) if w.room_membership_ready(*inbox, *seat).await? => Some(*seat),
				_ => None,
			},
			None => None,
		};
		let seat = if let Some(seat) = confirmed {
			seat
		} else {
			// Pending observations and all writer checks take the settling path.
			let snap = w.snapshot().await?;
			if room(&snap.intent, name)?.is_none() {
				if self.seats.is_some() {
					return Err("room changed while awaiting membership".into());
				}
				return Ok(true);
			}
			let snap = seated(w, name, snap).await?;
			room(&snap.intent, name)?.and_then(|r| r.seat).ok_or("missing seat")?
		};
		if w.room_management_identity(Coordinate::new(Role::RoomSeat, seat))
			.await?
			!= target.identity
		{
			return Err(Fault::Said(format!("different room already named {name}")));
		}
		Ok(false)
	}
}
pub(super) async fn join(rt: &Runtime, w: &Space, name: &str, target: &Target) -> Result<()> {
	let mut snap = w.snapshot().await?;
	let d = home(&snap.intent)?;
	if room(&snap.intent, name)?.is_some() {
		return Err("membership changed".into());
	}
	let row = invited(&operation()?, d, name)?;
	let source = Coordinate::new(Role::SessionAccess, row.source.ok_or("no membership source")?);
	let mut imports = vec![
		Import {
			coordinate: source,
			reference: w.reference().clone(),
			uri: None,
		},
		capabilities::import(rt, row.entrance().ok_or("no entrance")?, &target.link).await?,
	];
	snap.intent
		.conversations
		.try_push(Conversation::Room(Box::new(row)))
		.map_err(|_| "workspace full")?;
	w.resolve_imported_rooms(&mut imports, &mut snap.intent).await?;
	room(&snap.intent, name)?.ok_or("membership already exists under another name")?;
	w.prepare_acquisition(snap.revision, imports, &[], &snap.intent)?
		.submit()
		.await?;
	Ok(())
}
fn d_operator(intent: &Intent) -> Option<Coordinate> {
	intent
		.operators
		.as_slice()
		.first()
		.map(|k| Coordinate::new(Role::Operator, *k))
}

#[test]
fn planning_keeps_only_home_seats_and_preserves_ambiguity() -> Result<()> {
	let mut intent = Intent::empty();
	let directory: workspace::Directory = serde_json::from_value(
		json!({"id":"here","access":operation()?,"home":true,"nick":"bot","nickAllocation":"exact"}),
	)?;
	intent.directories.try_push(directory).unwrap();
	for name in ["one", "one", "two", "elsewhere"] {
		let mut row = invited(&operation()?, home(&intent)?, name)?;
		if name == "elsewhere" {
			row.directory = serde_json::from_value(json!("away"))?;
		}
		intent
			.conversations
			.try_push(Conversation::Room(Box::new(row)))
			.unwrap();
	}
	let index = seat_index(&intent)?;
	assert_eq!(index.len(), 2);
	assert!(matches!(index["one"], Seat::Ambiguous));
	assert!(matches!(index["two"], Seat::Pending));
	Ok(())
}
