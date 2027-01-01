//! A room joined by name through a held directory is joined by publication
//! at that directory. When that join lands unseen and its row is removed, the
//! leave goes back to the directory as `leavePublication`, naming the same
//! publication and the join's token, and the seat ends.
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
	let id = "room-32";
	let seated = async || host.send(upstream, "seated", &[]).await.unwrap().as_i64();
	let entrance_leaves = async || host.send(upstream, "entrance-leaves", &[]).await.unwrap().as_i64();
	host.send(upstream, "land-next-joins", &[1i64.into()]).await.unwrap();
	add_published_room(owner, workspace, id).await;
	reported
		.reached("the landed join by name", |report| {
			report.ready == rooms
				&& report.failures.len() == 1
				&& report.failures[0].1.to_string().contains("join-uncertain")
		})
		.await;
	assert_eq!(seated().await, Some(1), "the join by name took a seat");
	let answered = entrance_leaves().await;
	remove_room(owner, workspace, id).await;
	reported
		.reached("the removed row", |report| {
			report.ready == rooms && report.failures.is_empty()
		})
		.await;
	let left = environment::within(5_000, async {
		while entrance_leaves().await == answered {
			environment::yield_turn().await;
		}
	})
	.await;
	assert!(left.is_some(), "the directory answered no leave by publication");
	assert_eq!(seated().await, Some(0), "the seat the join by name took stayed");
}

/// Add room row `id` for the room the held directory lists under its
/// publication, as a page does when the person joins a listed room by name.
async fn add_published_room(owner: &managed::Session<Platform>, workspace: &Workspace<Platform>, id: &str) {
	let mut intent = workspace.snapshot().await.unwrap().intent;
	let workspace::Conversation::Room(mut room) = intent.conversations.as_slice()[0].clone() else {
		unreachable!()
	};
	room.id = rooms_application::fields::Text::new(id.into()).unwrap();
	room.name = rooms_application::fields::Text::new(id.into()).unwrap();
	room.access = None;
	room.public_entry = Some(workspace::PublicEntry {
		access: custody::FieldKey::new(
			std::num::NonZeroU64::new(1).unwrap(),
			std::num::NonZeroU64::new(1).unwrap(),
		),
	});
	room.publication = Some(rooms_application::fields::Text::new("exact-publication".into()).unwrap());
	intent
		.conversations
		.try_push(workspace::Conversation::Room(room))
		.unwrap();
	owner.replace_workspace(&intent).await.unwrap();
}
