//! A person's act is answered as state every report carries. A page that
//! reads only the session's newest report from its activity, as an attached
//! page and a reload do, still finds its press answered after the session
//! has reported again since.
use super::*;

pub(super) async fn run(scene: &Scene<'_>, reported: &mut Reports) {
	let Scene {
		host,
		owner,
		workspace,
		upstream,
		rooms,
		..
	} = scene;
	let rooms = *rooms;
	// One room's join ends unknown while every other room is joined, and the
	// person retries it.
	let id = "room-19";
	host.send(upstream, "break-next-joins", &[1i64.into()]).await.unwrap();
	add_room(owner, workspace, id).await;
	reported
		.reached("the uncertain join", |report| {
			report.ready == rooms && report.failures.len() == 1
		})
		.await;
	let generation = workspace.retry_membership(id).await.unwrap();
	settled(reported, rooms + 1).await;
	let report = newest(workspace).await;
	assert!(answers(&report, id, generation), "{report}");
	// Two rooms' joins end unknown, and the person retries both at once.
	let pair = ["room-20", "room-21"];
	host.send(upstream, "break-next-joins", &[2i64.into()]).await.unwrap();
	for id in pair {
		add_room(owner, workspace, id).await;
	}
	reported
		.reached("the uncertain joins", |report| {
			report.ready == rooms + 1 && report.failures.len() == 2
		})
		.await;
	let mut generations = Vec::new();
	for id in pair {
		generations.push(workspace.retry_membership(id).await.unwrap());
	}
	settled(reported, rooms + 3).await;
	let report = newest(workspace).await;
	for (id, generation) in pair.into_iter().zip(generations) {
		assert!(answers(&report, id, generation), "{id}: {report}");
	}
	// A change whose join fails the same way as before is answered too, with
	// that failure.
	host.send(upstream, "break-next-joins", &[1i64.into()]).await.unwrap();
	let mut intent = workspace.snapshot().await.unwrap().intent;
	let changed = intent
		.conversations
		.as_mut_slice()
		.iter_mut()
		.find_map(|row| match row {
			workspace::Conversation::Room(room) if room.id.text().as_str() == Some(id) => Some(room),
			_ => None,
		})
		.unwrap();
	changed.publication = Some(rooms_application::fields::Text::new("changed".into()).unwrap());
	owner.replace_workspace(&intent).await.unwrap();
	let generation = workspace.membership_changed(id).await.unwrap();
	reported
		.reached("the answered change", |report| {
			report.answers(id, generation) && report.failures.iter().any(|(target, _)| target.parts() == ("room", id))
		})
		.await;
	for id in [id, pair[0], pair[1]] {
		remove_room(owner, workspace, id).await;
	}
	settled(reported, rooms).await;
}

/// Wait for a report with `ready` rooms and no failure that holds no act
/// under way, so the pass that answered has reported again since.
async fn settled(reported: &mut Reports, ready: usize) {
	reported
		.reached("the settled pass", |report| {
			report.ready == ready && report.failures.is_empty() && report.retrying.is_empty()
		})
		.await;
}

/// The newest membership report the session's activity holds, as a page
/// that starts reading now meets it first.
pub(super) async fn newest(workspace: &Workspace<Platform>) -> serde_json::Value {
	let reader = workspace.activity_reader().await.unwrap();
	let page: serde_json::Value = serde_json::from_str(&reader.read("", false).await.unwrap()).unwrap();
	let data: serde_json::Value = serde_json::from_str(page["data"].as_str().unwrap()).unwrap();
	assert_eq!(data["notice"]["kind"], "membership", "{data}");
	data["notice"]["report"].clone()
}

fn answers(report: &serde_json::Value, id: &str, generation: u64) -> bool {
	report["answered"][id]
		.as_u64()
		.is_some_and(|answered| answered >= generation)
}
