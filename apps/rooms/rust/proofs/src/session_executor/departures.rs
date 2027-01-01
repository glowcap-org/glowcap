//! A room's leave runs apart from the person's work. A leave that never
//! answers holds up no other room's retry. A removed room that comes back
//! under a new row id gives up its leave before it joins, so that leave
//! never takes the new seat. A leave has its own id, and the person's retry
//! of a failed leave is answered under that id by the report that holds the
//! leave's outcome, and every report until then shows it under way. A page
//! reads each report from the session's activity. A leave is done once the
//! seat is gone however it went, and a row that joins its room again gives
//! up its earlier leave.
use super::uncertain_rows::{add_named_room, add_room, remove_room};
use super::*;
use rooms_application::content::session::workspace;
use rooms_glowcap::client::workspace::Workspace;
use tokio::sync::watch;
mod by_name;
mod journal;
mod leave_acts;
mod seat_ends;
mod shared_seat;

type Failures = Vec<(managed::MembershipTarget, rooms_runtime::Error)>;
/// One report: the memberships ready, their failures, the act generation
/// answered for each row and for each leave, and the acts still under way.
#[derive(Clone, Debug)]
struct Report {
	ready: usize,
	failures: Failures,
	answered: std::collections::BTreeMap<String, u64>,
	retrying: Vec<String>,
	leaves_answered: std::collections::BTreeMap<String, u64>,
	leaves_retrying: Vec<String>,
}
impl Report {
	/// Whether this report answers row `id`'s act of `generation`.
	fn answers(&self, id: &str, generation: u64) -> bool {
		self.answered.get(id).is_some_and(|answered| *answered >= generation)
	}
	/// Whether this report answers leave `id`'s act of `generation`.
	fn answers_leave(&self, id: &str, generation: u64) -> bool {
		self.leaves_answered
			.get(id)
			.is_some_and(|answered| *answered >= generation)
	}
	/// The id of the failed leave of room `name`, which is never a row's.
	fn leave_of(&self, name: &str) -> Option<String> {
		self.failures.iter().find_map(|(target, _)| match target {
			managed::MembershipTarget::Leave { id, place, .. } if place.room() == Some(name) => Some(id.clone()),
			_ => None,
		})
	}
}

/// The bounded wait a membership's retirement runs under, which the stalled
/// leave holds.
const RETIREMENT: &str = "Result<(), glowcap::failure::Error>";

/// The session, its room, and the rooms joined when the scenario starts.
struct Scene<'a> {
	host: &'a Host,
	owner: &'a managed::Session<Platform>,
	workspace: Workspace<Platform>,
	platform: &'a Platform,
	upstream: &'a Ref,
	retirements: &'a Cell<usize>,
	rooms: usize,
}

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
	let intent = workspace.snapshot().await.unwrap().intent;
	let rooms = intent
		.conversations
		.as_slice()
		.iter()
		.filter(|row| matches!(row, workspace::Conversation::Room(_)))
		.count();
	let scene = Scene {
		host,
		owner,
		workspace,
		platform,
		upstream,
		retirements,
		rooms,
	};
	let joined = joins.get();
	let (mut activity, mut reported) = supervise(owner, source);
	reported
		.reached("the rooms", |report| {
			report.ready == rooms && report.failures.is_empty()
		})
		.await;
	assert_eq!(joins.get(), joined + rooms, "a new supervision joins each room");
	stalled_leave(&scene, &mut reported).await;
	assert_eq!(joins.get(), joined + rooms + 2, "a broken join and its retry");
	// Every other bounded wait runs on a clock this scenario moves, so no
	// leave tries again unless the scenario passes its backoff.
	let clock = watch::channel(0u64).0;
	*platform.clock_ms.borrow_mut() = Some(clock.clone());
	returned_room(&scene, &clock, &mut reported).await;
	assert_eq!(
		joins.get(),
		joined + rooms + 4,
		"a landed join and the returned row's join"
	);
	retried_leave(&scene, &mut reported).await;
	assert_eq!(joins.get(), joined + rooms + 4, "a retried leave joins nothing");
	seat_ends::run(&scene, &clock, &mut reported).await;
	assert_eq!(joins.get(), joined + rooms + 8, "each scenario's room joins once");
	journal::run(&scene, &mut reported).await;
	leave_acts::run(&scene, &clock, &mut reported).await;
	shared_seat::run(&scene, &mut reported).await;
	by_name::run(&scene, &mut reported).await;
	*platform.clock_ms.borrow_mut() = None;
	activity.close().await.unwrap();
}

/// A joined room's leave never answers. Another room's **Retry joining** is
/// answered with that room joined while the leave still waits.
async fn stalled_leave(scene: &Scene<'_>, reported: &mut Reports) {
	let Scene {
		host,
		owner,
		workspace,
		platform,
		upstream,
		retirements,
		rooms,
	} = scene;
	let rooms = *rooms;
	let id = "room-14";
	host.send(upstream, "break-next-joins", &[1i64.into()]).await.unwrap();
	add_room(owner, workspace, id).await;
	let target = managed::MembershipTarget::Room(id.into());
	reported
		.reached("the uncertain join", |report| {
			report.ready == rooms && report.failures.len() == 1 && report.failures[0].0 == target
		})
		.await;
	let intent = workspace.snapshot().await.unwrap().intent;
	let workspace::Conversation::Room(first) = &intent.conversations.as_slice()[0] else {
		unreachable!()
	};
	let first = first.id.text().as_str().unwrap().to_owned();
	let (named, left) = (platform.named_waits.get(), retirements.get());
	platform.only.set(Some(RETIREMENT));
	platform.stalling.set(1);
	platform.stalled.set(true);
	remove_room(owner, workspace, &first).await;
	let held = environment::within(5_000, async {
		while platform.named_waits.get() == named {
			environment::yield_turn().await;
		}
	})
	.await;
	assert!(held.is_some(), "the removed room's leave never started");
	let generation = workspace.retry_membership(id).await.unwrap();
	reported
		.reached("the retried join beside a waiting leave", |report| {
			report.answers(id, generation) && report.ready == rooms && report.failures.is_empty()
		})
		.await;
	assert_eq!(retirements.get(), left, "the removed room's leave still waits");
	platform.stalled.set(false);
	platform.only.set(None);
	let settled = environment::within(5_000, async {
		while retirements.get() == left {
			environment::yield_turn().await;
		}
	})
	.await;
	assert!(settled.is_some(), "the waiting leave never reached the room");
}

/// A removed room whose join landed unseen has its leave refused. The person
/// adds the room again by name, as a page does, under a new row id. The
/// leave is given up before that row joins, so the connection keeps exactly
/// the new seat, no report shows the leave, and no retry of it is taken.
async fn returned_room(scene: &Scene<'_>, clock: &watch::Sender<u64>, reported: &mut Reports) {
	let Scene {
		host,
		owner,
		workspace,
		upstream,
		rooms,
		..
	} = scene;
	let rooms = *rooms;
	let id = "room-15";
	let seated = async || host.send(upstream, "seated", &[]).await.unwrap().as_i64();
	host.send(upstream, "land-next-joins", &[1i64.into()]).await.unwrap();
	add_room(owner, workspace, id).await;
	reported
		.reached("the landed join", |report| {
			report.ready == rooms
				&& report.failures.len() == 1
				&& report.failures[0].1.to_string().contains("join-uncertain")
		})
		.await;
	host.send(upstream, "refuse-next-leaves", &[1_000i64.into()])
		.await
		.unwrap();
	remove_room(owner, workspace, id).await;
	reported
		.reached("the refused leave", |report| {
			report.failures.len() == 1 && report.leave_of(id).is_some()
		})
		.await;
	let leave = reported.last().leave_of(id).unwrap();
	assert_ne!(leave, id, "a leave is named apart from its row");
	assert_eq!(seated().await, Some(1), "a refused leave keeps the seat");
	host.send(upstream, "refuse-next-leaves", &[0i64.into()]).await.unwrap();
	add_named_room(owner, workspace, RETURNED, id).await;
	reported
		.reached("the returned room", |report| {
			report.ready == rooms + 1 && report.failures.is_empty()
		})
		.await;
	assert!(
		workspace.retry_leave(&leave).await.is_err(),
		"a leave given up for the returned room takes no retry"
	);
	// Time passes every leave's backoff, so a leave still held would now
	// reach the room and take the seat.
	let now = *clock.borrow();
	clock.send_replace(now + 600_000);
	// A held leave reaches the room within moments of its backoff passing.
	environment::within(1_000, std::future::pending::<()>()).await;
	assert_eq!(seated().await, Some(1), "the returned room holds exactly its new seat");
}

/// The id the returned room's row takes, apart from the row it replaced.
const RETURNED: &str = "room-15-again";

/// The person retries a refused leave once the room would take it. The
/// retry shows under way under the leave's id until the report that holds
/// the leave settled answers it, and no backoff passes meanwhile.
async fn retried_leave(scene: &Scene<'_>, reported: &mut Reports) {
	let Scene {
		host,
		owner,
		workspace,
		upstream,
		retirements,
		rooms,
		..
	} = scene;
	let rooms = *rooms;
	let name = "room-15";
	host.send(upstream, "refuse-next-leaves", &[1_000i64.into()])
		.await
		.unwrap();
	remove_room(owner, workspace, RETURNED).await;
	reported
		.reached("the refused leave", |report| {
			report.ready == rooms && report.failures.len() == 1 && report.leave_of(name).is_some()
		})
		.await;
	let leave = reported.last().leave_of(name).unwrap();
	host.send(upstream, "refuse-next-leaves", &[0i64.into()]).await.unwrap();
	let left = retirements.get();
	let from = reported.seen;
	let generation = workspace.retry_leave(&leave).await.unwrap();
	reported
		.reached("the answered leave", |report| {
			report.answers_leave(&leave, generation) && report.failures.is_empty()
		})
		.await;
	assert_eq!(retirements.get(), left + 1, "the retry leaves the seat");
	let history = reported.history.borrow().clone();
	let answer = history[from..]
		.iter()
		.position(|report| report.answers_leave(&leave, generation))
		.unwrap();
	assert!(
		history[from..from + answer]
			.iter()
			.any(|report| report.leaves_retrying.contains(&leave)),
		"no report showed the retry under way: {:?}",
		&history[from..]
	);
	// A page that starts reading now, as an attached page does, meets the
	// session's latest membership report first.
	let reader = workspace.activity_reader().await.unwrap();
	let page: serde_json::Value = serde_json::from_str(&reader.read("", false).await.unwrap()).unwrap();
	let data: serde_json::Value = serde_json::from_str(page["data"].as_str().unwrap()).unwrap();
	assert_eq!(data["target"]["kind"], "session", "{data}");
	assert_eq!(data["notice"]["kind"], "membership", "{data}");
	assert_eq!(data["notice"]["report"]["failures"], serde_json::json!([]), "{data}");
	assert_eq!(data["notice"]["report"]["ready"], rooms, "{data}");
}

fn supervise(owner: &managed::Session<Platform>, source: &Ref) -> (managed::WorkspaceActivity<Platform>, Reports) {
	let (reports, history) = watch::channel(Vec::<Report>::new());
	let activity = owner
		.supervise_workspace(
			source,
			"ocapn://member.id",
			realization::Entropy::seeded(900),
			managed::MembershipKinds::ROOMS,
			|_| Box::new(|_| Ok(Argument::Void)),
			move |report| {
				let report = report.expect("workspace activity admission");
				reports.send_modify(|history| {
					history.push(Report {
						ready: report.ready,
						failures: report.failures.clone(),
						answered: report.answered.clone(),
						retrying: report.retrying.clone(),
						leaves_answered: report.leaves_answered.clone(),
						leaves_retrying: report.leaves_retrying.clone(),
					})
				});
			},
		)
		.unwrap();
	(activity, Reports { history, seen: 0 })
}

/// Every report of one activity, read in order.
struct Reports {
	history: watch::Receiver<Vec<Report>>,
	seen: usize,
}
impl Reports {
	/// The last report read.
	fn last(&self) -> Report {
		self.history.borrow()[self.seen - 1].clone()
	}
	/// Wait for a report after the last one read that `holds`.
	async fn reached(&mut self, what: &str, holds: impl Fn(&Report) -> bool) {
		let found = environment::within(5_000, async {
			loop {
				let history = self.history.borrow_and_update().clone();
				if let Some(at) = history[self.seen..].iter().position(&holds) {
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
