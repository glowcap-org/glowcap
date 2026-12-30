//! Prove the first private offer on two real managed reciprocal inboxes.
use super::attached::{first_directory, said, until};
use super::session_rig::{Fixture, attach, free_port, host, run_within, wait_for_return_route, wait_for_room_seat};
use glowcap::PendingWork;
use rooms_application::{
	content::session::{
		custody::FieldKey,
		records::continuation::{Route, Secret},
		workspace::Conversation,
	},
	room::{message::LineId, place::Place},
};
use rooms_glowcap::client::direct::continuation::Offer;
use rooms_services::session::attached::{EffectStatus, Notice, Opened, Reach, Shared};
use std::time::Duration;

#[test]
fn the_reciprocal_inbox_keeps_only_an_offer_for_its_exact_original_prompt() {
	let fixture = Fixture::start("direct-offer", &["attached-one", "attached-two"], "attached-room");
	offer_for_delivered_prompt(fixture, EffectStatus::Committed);
}

#[test]
fn an_offer_can_outrun_the_sender_receipt_for_a_delivered_prompt() {
	let mut fixture = Fixture::start_on(
		"direct-offer-early",
		&["attached-one", "attached-two"],
		"attached-room",
		&[free_port()],
	);
	fixture.peers[0].restart_at(Some("expire-line-observation"));
	offer_for_delivered_prompt(fixture, EffectStatus::Unknown);
}

#[test]
fn explicitly_closing_a_dm_does_not_break_a_delivered_prompts_pending_settlement() {
	let mut fixture = Fixture::start_on(
		"direct-close-settle",
		&["attached-one", "attached-two"],
		"attached-room",
		&[free_port()],
	);
	fixture.peers[0].restart_at(Some("pause-line-settlement"));
	prove_offer(fixture, EffectStatus::Unknown, true, None);
}

fn offer_for_delivered_prompt(fixture: Fixture, status: EffectStatus) {
	prove_offer(fixture, status, false, None);
}

#[test]
fn a_delivered_direct_upload_keeps_its_file_outcome_when_the_dm_closes() {
	let mut fixture = Fixture::start_on(
		"direct-close-upload",
		&["attached-one", "attached-two"],
		"attached-room",
		&[free_port()],
	);
	fixture.peers[0].restart_at(Some("pause-line-settlement"));
	let file = fixture.temp.join("prompt.txt");
	std::fs::write(&file, b"One attached file").unwrap();
	let source = rooms_services::session::attached::Outgoing::open(&file).unwrap();
	prove_offer(fixture, EffectStatus::Unknown, true, Some(source));
}

fn prove_offer(
	fixture: Fixture,
	status: EffectStatus,
	close_before_settlement: bool,
	file: Option<rooms_services::session::attached::Outgoing>,
) {
	let (one, two) = (&fixture.peers[0], &fixture.peers[1]);
	run_within(Duration::from_secs(60), async {
		let author = host().await;
		let peer = host().await;
		let asking = attach(&author, &one.link).await;
		let answering = attach(&peer, &two.link).await;
		wait_for_room_seat(&asking, &fixture.room_id(0)).await;
		let directory = first_directory(&asking).await;
		let Reach::Introduce(intro) = asking
			.reach_direct(&asking.snapshot().await.unwrap(), &directory, "attached-two")
			.await
			.unwrap()
		else {
			panic!("a fresh peer requires introduction");
		};
		let Opened::Opened { conversation, .. } = asking.introduce("offer-dm", None, &intro).await.unwrap() else {
			panic!("the introduction did not install the direct route");
		};
		wait_for_return_route(&two.state, "offer-dm");
		let base = asking.revision().await.unwrap();
		if let Some(file) = file.as_ref() {
			let sent = asking
				.send_files(
					"offer-prompt",
					&conversation,
					Place::Main,
					"a pending question",
					std::slice::from_ref(file),
					100,
				)
				.await
				.unwrap();
			assert_ne!(sent.sent.status, EffectStatus::Unsent);
		} else {
			let posted = asking
				.say_at("offer-prompt", base, &conversation, "a pending question")
				.await
				.unwrap();
			assert_eq!(posted, status);
		}
		let received = until(&answering, &mut String::new(), said("a pending question")).await;
		let Notice::Line(line) = received.notice else {
			panic!("the peer did not receive the line")
		};
		let Some(Shared::Direct { number, .. }) = line.shared else {
			panic!("the prompt requires its author number")
		};
		let route = answering
			.posting_snapshot()
			.await
			.unwrap()
			.intent
			.conversations
			.as_slice()
			.iter()
			.find_map(|row| match row {
				Conversation::Direct(dm) if dm.id.text().as_str() == Some(received.conversation.id.as_str()) => {
					Some(Route {
						access: dm.installed_access()?,
						inbox: dm.inbox?,
					})
				}
				_ => None,
			})
			.expect("reciprocal route remains installed");
		let offer = Offer {
			prompt: LineId::new(number).unwrap(),
			turn: [4; 32],
			secret: Secret::new([5; 32]).unwrap(),
		};
		let absent = Offer {
			prompt: LineId::new(LineId::MAX - 1).unwrap(),
			turn: offer.turn,
			secret: offer.secret.clone(),
		};
		if file.is_none() {
			assert!(
				answering
					.offer_direct_continuation(route.access, &absent)
					.await
					.is_err()
			);
			answering
				.offer_direct_continuation(route.access, &offer)
				.await
				.expect("the author retained the exact offer");
			answering
				.offer_direct_continuation(route.access, &offer)
				.await
				.expect("an exact offer replay is acknowledged");
			let changed = Offer {
				secret: Secret::new([6; 32]).unwrap(),
				..offer
			};
			assert!(
				answering
					.offer_direct_continuation(route.access, &changed)
					.await
					.is_err()
			);
			if status == EffectStatus::Committed {
				// A fresh reader can ask the live workspace owner to recover
				// this offer. The unchanged route needs no transferred watch.
				let reader = host().await;
				let workspace = super::receipts_late::second_client(&reader, &one.link).await;
				let route = asking
					.posting_snapshot()
					.await
					.unwrap()
					.intent
					.conversations
					.as_slice()
					.iter()
					.find_map(|row| match row {
						Conversation::Direct(dm) if dm.id.text().as_str() == Some(&conversation) => Some(Route {
							access: dm.installed_access()?,
							inbox: dm.inbox?,
						}),
						_ => None,
					})
					.expect("the asking workspace retains the original route");
				let fabricated = Route {
					inbox: FieldKey::from_entropy([11; 16]).unwrap(),
					..route
				};
				assert!(workspace.resume_direct_turns(fabricated).await.is_err());
				let recovery = workspace.resume_direct_turns(route).await.unwrap();
				assert!(recovery.watches.is_empty());
				assert!(!recovery.retry);
				drop(workspace);
				reader.close(PendingWork::Cancel).await.unwrap();
			}
		}
		if close_before_settlement {
			let revision = asking.revision().await.unwrap();
			assert_eq!(
				asking
					.command(
						"close-while-settling",
						revision,
						"closeDirect",
						std::slice::from_ref(&conversation)
					)
					.await
					.unwrap(),
				EffectStatus::Committed
			);
			let holder = host().await;
			let workspace = super::receipts_late::second_client(&holder, &one.link).await;
			let pending = workspace.recover_effect("offer-prompt").await.unwrap().unwrap();
			assert_eq!(pending.status().await.unwrap(), EffectStatus::Unknown);
			pending.resume().await.unwrap();
			tokio::time::timeout(Duration::from_secs(8), async {
				loop {
					if pending.status().await.unwrap() == EffectStatus::Committed {
						break;
					}
					tokio::time::sleep(Duration::from_millis(20)).await;
				}
			})
			.await
			.expect("Close must not keep the original send from settling");
			if file.is_some() {
				let outcome: rooms_application::content::session::uploads::Outcome =
					serde_json::from_str(&pending.result_text().await.unwrap()).unwrap();
				assert!(outcome.line.is_none());
				assert!(outcome.id.is_some());
				assert!(outcome.files_complete);
			}
			drop((pending, workspace));
			holder.close(PendingWork::Cancel).await.unwrap();
		}
		drop((asking, answering));
		peer.close(PendingWork::Cancel).await.unwrap();
		author.close(PendingWork::Cancel).await.unwrap();
	});
	fixture.finish();
}
