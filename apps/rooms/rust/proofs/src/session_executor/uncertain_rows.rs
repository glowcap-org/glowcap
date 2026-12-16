//! A row that changes while its worker's admission outcome is unknown gets its
//! next worker at once. The old worker confirmed no membership, so it retires
//! locally and sends no leave. A row removed in that state leaves through the
//! room's entrance, so a seat its join landed is given up.
use super::*;
use rooms_application::content::session::workspace;
use rooms_glowcap::client::workspace::Workspace;
use tokio::sync::watch;

type Report = (usize, Vec<(managed::MembershipTarget, rooms_runtime::Error)>);

/// A room whose join ends unknown, then changes as Rejoin by name changes it,
/// is entered with one more join and no leave. So is a room whose join landed
/// but whose answer was lost. Its second join comes from the same connection,
/// which the room settles to the landed seat
/// (`a_join_sent_again_on_its_connection_keeps_one_seat`). A directory whose
/// registration ends unknown, then is renamed, registers under the new name,
/// and one registered again gives up its earlier name's failed leave.
/// A removed room whose join never landed has no seat to leave, and one whose
/// join landed unseen leaves that seat, reporting a refused leave under its
/// own target until the room takes it. Each refused leave tries again on its
/// own, with no change to wake it. A joined room whose row changes sends no
/// leave, because the replacement's join takes the old seat.
pub(super) async fn run(
	host: &Host,
	owner: &managed::Session<Platform>,
	source: &Ref,
	platform: &Platform,
	upstream: &Ref,
	joins: &Cell<usize>,
	retirements: &Cell<usize>,
) {
	let workspace = Workspace::local(host.clone(), platform.clone(), source.clone());
	// Every room asks to join again, as the person's reconnect asks.
	let mut intent = workspace.snapshot().await.unwrap().intent;
	let mut rooms = 0;
	for row in intent.conversations.as_mut_slice() {
		if let workspace::Conversation::Room(room) = row {
			room.retire_connection();
			room.reconnect = workspace::Reconnect::Requested;
			rooms += 1;
		}
	}
	owner.replace_workspace(&intent).await.unwrap();
	let (mut activity, mut reported) = supervise(owner, source, managed::MembershipKinds::ROOMS);
	reported
		.reached("the rooms", |ready, failures| ready == rooms && failures.is_empty())
		.await;
	for (id, fault) in [("room-9", "break-next-joins"), ("room-10", "land-next-joins")] {
		let (before, left) = (joins.get(), retirements.get());
		host.send(upstream, fault, &[1i64.into()]).await.unwrap();
		add_room(owner, &workspace, id).await;
		let target = managed::MembershipTarget::Room(id.into());
		reported
			.reached("the uncertain join", |ready, failures| {
				ready == rooms
					&& failures.len() == 1
					&& failures[0].0 == target
					&& failures[0].1.to_string().contains("join-uncertain")
			})
			.await;
		assert_eq!(joins.get(), before + 1, "{fault}");
		// The row changes, as Rejoin by name changes it.
		let mut intent = workspace.snapshot().await.unwrap().intent;
		let row = room_mut(&mut intent, id);
		row.publication = Some(rooms_application::fields::Text::new("renamed".into()).unwrap());
		owner.replace_workspace(&intent).await.unwrap();
		reported
			.reached("the changed row", |ready, failures| {
				ready == rooms + 1 && failures.is_empty()
			})
			.await;
		assert_eq!(joins.get(), before + 2, "{fault}: the changed row joins once");
		assert_eq!(retirements.get(), left, "{fault}: an unconfirmed join sends no leave");
		remove_room(owner, &workspace, id).await;
		reported
			.reached("the removed row", |ready, failures| {
				ready == rooms && failures.is_empty()
			})
			.await;
		// The removed row's leave runs apart from the pass and gives up the
		// seat the changed row's join confirmed.
		let seat_left = environment::within(5_000, async {
			while retirements.get() == left {
				environment::yield_turn().await;
			}
		})
		.await;
		assert!(seat_left.is_some(), "{fault}: the removed row left no seat");
		assert_eq!(retirements.get(), left + 1, "{fault}: the removed row leaves one seat");
	}
	let unseen = async || host.send(upstream, "unseen-seats", &[]).await.unwrap().as_i64();
	let entrance_leaves = async || host.send(upstream, "entrance-leaves", &[]).await.unwrap().as_i64();
	for (id, fault) in [("room-11", "break-next-joins"), ("room-12", "land-next-joins")] {
		let left = retirements.get();
		let answered = entrance_leaves().await;
		host.send(upstream, fault, &[1i64.into()]).await.unwrap();
		add_room(owner, &workspace, id).await;
		reported
			.reached("the uncertain join", |ready, failures| {
				ready == rooms && failures.len() == 1 && failures[0].1.to_string().contains("join-uncertain")
			})
			.await;
		let landed = fault == "land-next-joins";
		assert_eq!(unseen().await, Some(i64::from(landed)), "{fault}");
		if landed {
			host.send(upstream, "refuse-next-leaves", &[1_000i64.into()])
				.await
				.unwrap();
		}
		remove_room(owner, &workspace, id).await;
		if landed {
			reported
				.reached("the refused entrance leave", |ready, failures| {
					ready == rooms
						&& failures.len() == 1
						&& matches!(&failures[0].0, managed::MembershipTarget::Leave { place, .. } if place.room() == Some(id))
						&& failures[0].1.to_string().contains("the room is leaving other members")
				})
				.await;
			assert_eq!(unseen().await, Some(1), "a refused leave keeps the seat");
			host.send(upstream, "refuse-next-leaves", &[0i64.into()]).await.unwrap();
		}
		reported
			.reached("the left room", |ready, failures| ready == rooms && failures.is_empty())
			.await;
		// The leave runs apart from the pass, so the room answers it after
		// the report that no longer counts the row.
		let mut left_room = false;
		for _ in 0..500 {
			if entrance_leaves().await != answered {
				left_room = true;
				break;
			}
			environment::yield_turn().await;
		}
		assert!(left_room, "{fault}: the room answered no leave");
		assert_eq!(
			unseen().await,
			Some(0),
			"{fault}: the room no longer seats the connection"
		);
		assert_eq!(retirements.get(), left, "{fault}: no confirmed seat is left");
	}
	// A joined room's row changes while the room refuses every leave. The
	// replacement joins the same room on the same connection, which takes
	// the old seat, so the old membership's leave is given up: nothing
	// reaches the room and no leave fails.
	let (before, left) = (joins.get(), retirements.get());
	host.send(upstream, "refuse-next-leaves", &[1_000i64.into()])
		.await
		.unwrap();
	let mut intent = workspace.snapshot().await.unwrap().intent;
	let workspace::Conversation::Room(first) = &intent.conversations.as_slice()[0] else {
		unreachable!()
	};
	let id = first.id.text().as_str().unwrap().to_owned();
	room_mut(&mut intent, &id).publication = Some(rooms_application::fields::Text::new("renamed".into()).unwrap());
	owner.replace_workspace(&intent).await.unwrap();
	reported
		.reached("the replacement", |ready, failures| {
			ready == rooms && failures.is_empty()
		})
		.await;
	assert_eq!(joins.get(), before + 1, "the changed row joins once");
	environment::within(500, std::future::pending::<()>()).await;
	assert!(
		reported.history.borrow()[reported.seen..]
			.iter()
			.all(|(_, failures)| failures.is_empty()),
		"a withdrawn leave failed: {:?}",
		&reported.history.borrow()[reported.seen..]
	);
	assert_eq!(retirements.get(), left, "the withdrawn leave reached the room");
	host.send(upstream, "refuse-next-leaves", &[0i64.into()]).await.unwrap();
	activity.close().await.unwrap();
	// The directory registers under the session's own source while this
	// proof runs, and stops registering at its end. Rooms keep still, so a
	// rename rejoins none.
	let directories = managed::MembershipKinds {
		rooms: false,
		..managed::MembershipKinds::ROOMS
	};
	let (mut activity, mut reported) = supervise(owner, source, directories);
	host.send(upstream, "break-next-registrations", &[1i64.into()])
		.await
		.unwrap();
	let registered = rename(owner, &workspace, Some("renamed")).await;
	let target = managed::MembershipTarget::Directory(registered.clone());
	reported
		.reached("the uncertain registration", |_, failures| {
			failures
				.iter()
				.any(|(failed, error)| failed == &target && error.to_string().contains("registration-uncertain"))
		})
		.await;
	rename(owner, &workspace, Some("renamed-again")).await;
	reported
		.reached("the renamed directory", |ready, failures| {
			ready == 1 && failures.is_empty()
		})
		.await;
	assert_eq!(
		host.send(upstream, "last-registered", &[]).await.unwrap().as_str(),
		Some("renamed-again")
	);
	// The directory refuses the name's leave, so the unregistered row's
	// leave fails under its own target. Registering again on the same
	// connection replaces that name, so the leave is given up and its
	// failure goes with it.
	host.send(upstream, "refuse-next-leaves", &[1_000i64.into()])
		.await
		.unwrap();
	rename(owner, &workspace, None).await;
	reported
		.reached("the refused leave of the name", |ready, failures| {
			ready == 0
				&& failures
					.iter()
					.any(|(failed, _)| matches!(failed, managed::MembershipTarget::Leave { .. }))
		})
		.await;
	rename(owner, &workspace, Some("registered-again")).await;
	reported
		.reached("the directory registered again", |ready, failures| {
			ready == 1 && failures.is_empty()
		})
		.await;
	host.send(upstream, "refuse-next-leaves", &[0i64.into()]).await.unwrap();
	rename(owner, &workspace, None).await;
	reported
		.reached("the unregistered directory", |ready, failures| {
			ready == 0 && failures.is_empty()
		})
		.await;
	activity.close().await.unwrap();
}

/// Supervise `kinds` of the workspace's rows, keeping every pass's report.
fn supervise(
	owner: &managed::Session<Platform>,
	source: &Ref,
	kinds: managed::MembershipKinds,
) -> (managed::WorkspaceActivity<Platform>, Reports) {
	let (reports, history) = watch::channel(Vec::<Report>::new());
	let activity = owner
		.supervise_workspace(
			source,
			"ocapn://member.id",
			realization::Entropy::seeded(800),
			kinds,
			|_| Box::new(|_| Ok(Argument::Void)),
			move |report| {
				let report = report.expect("workspace activity admission");
				reports.send_modify(|history| history.push((report.ready, report.failures.clone())));
			},
		)
		.unwrap();
	(activity, Reports { history, seen: 0 })
}

/// Rename the first directory, registering under the session's source, or
/// restore its name with no registration. Answers the directory's id.
async fn rename(owner: &managed::Session<Platform>, workspace: &Workspace<Platform>, nick: Option<&str>) -> String {
	let mut intent = workspace.snapshot().await.unwrap().intent;
	let directory = &mut intent.directories.as_mut_slice()[0];
	directory.nick = rooms_application::fields::Text::new(nick.unwrap_or("member").into()).unwrap();
	directory.source = nick.map(|_| {
		custody::FieldKey::new(
			std::num::NonZeroU64::new(7).unwrap(),
			std::num::NonZeroU64::new(1).unwrap(),
		)
	});
	let id = directory.id.text().as_str().unwrap().to_owned();
	owner.replace_workspace(&intent).await.unwrap();
	id
}

/// Add a room row `id` copied from the first room.
/// Add room row `id` for the room of the same name.
pub(super) async fn add_room(owner: &managed::Session<Platform>, workspace: &Workspace<Platform>, id: &str) {
	add_named_room(owner, workspace, id, id).await;
}

/// Add room row `id` for room `name`, as a page does when the person adds
/// a room by name.
pub(super) async fn add_named_room(
	owner: &managed::Session<Platform>,
	workspace: &Workspace<Platform>,
	id: &str,
	name: &str,
) {
	let mut intent = workspace.snapshot().await.unwrap().intent;
	let workspace::Conversation::Room(mut room) = intent.conversations.as_slice()[0].clone() else {
		unreachable!()
	};
	room.id = rooms_application::fields::Text::new(id.into()).unwrap();
	room.name = rooms_application::fields::Text::new(name.into()).unwrap();
	intent
		.conversations
		.try_push(workspace::Conversation::Room(room))
		.unwrap();
	owner.replace_workspace(&intent).await.unwrap();
}

pub(super) async fn remove_room(owner: &managed::Session<Platform>, workspace: &Workspace<Platform>, id: &str) {
	let mut intent = workspace.snapshot().await.unwrap().intent;
	let added = intent
		.conversations
		.as_slice()
		.iter()
		.position(|row| matches!(row, workspace::Conversation::Room(room) if room.id.text().as_str() == Some(id)))
		.unwrap();
	intent.conversations.remove(added);
	owner.replace_workspace(&intent).await.unwrap();
}

fn room_mut<'a>(intent: &'a mut workspace::Intent, id: &str) -> &'a mut workspace::Room {
	intent
		.conversations
		.as_mut_slice()
		.iter_mut()
		.find_map(|row| match row {
			workspace::Conversation::Room(room) if room.id.text().as_str() == Some(id) => Some(room),
			_ => None,
		})
		.unwrap()
}

/// Every report of one activity, read in order, so a passing state is seen
/// even when the next pass reports over it.
struct Reports {
	history: watch::Receiver<Vec<Report>>,
	seen: usize,
}
impl Reports {
	/// Wait for a report after the last one read that `holds`.
	async fn reached(
		&mut self,
		what: &str,
		holds: impl Fn(usize, &[(managed::MembershipTarget, rooms_runtime::Error)]) -> bool,
	) {
		let found = environment::within(5_000, async {
			loop {
				let history = self.history.borrow_and_update().clone();
				if let Some(at) = history[self.seen..]
					.iter()
					.position(|(ready, failures)| holds(*ready, failures))
				{
					self.seen += at + 1;
					return;
				}
				self.history.changed().await.unwrap();
			}
		})
		.await;
		assert!(
			found.is_some(),
			"{what} did not settle: {:?}",
			&self.history.borrow()[self.seen..]
		);
	}
}
