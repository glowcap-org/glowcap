//! A bridged channel gives up the seat a connection holds when that
//! connection calls `leave` on the channel's entrance, as a join that landed
//! unseen left it no seat reference. The leave names its join's token. It is
//! told when the connection holds no seat under that token, and it never ends
//! another connection's seat or one a later join took.
use super::{cap, member};
use glowcap::{Argument, ConnectOptions, PendingWork, Session};
use rooms_application::failure::FailureCode;
use rooms_glowcap::client::binding_failure;

/// `session` and a second connection each sit in `#a` through the bridged
/// channel's entrance.
pub(super) async fn scenario(session: &Session, location: &str) {
	let runtime = super::super::super::runtime().await;
	let other = runtime
		.connect(&glowcap::parse_locator(location).unwrap(), ConnectOptions::default())
		.await
		.unwrap();
	let entrance = |session: Session| async move {
		let directory = session.fetch("directory").await.unwrap();
		cap(session.send(&directory, "enter", &["net/#a".into()]).await.unwrap())
	};
	let not_member = |refused: &glowcap::Error| binding_failure(refused).map(|failure| failure.code);
	let (mine, theirs) = (entrance(session.borrowed()).await, entrance(other.borrowed()).await);
	let refused = other.send(&theirs, "leave", &["first".into()]).await.unwrap_err();
	assert_eq!(not_member(&refused), Some(FailureCode::NotRoomMember), "{refused}");
	let join = |session: &Session, entrance: &glowcap::Ref, nick: &str, token: &str| {
		let inbox = session.spawn_owned(|_, _| Ok(Argument::Void)).unwrap();
		session.send(entrance, "subscribe", &[nick.into(), inbox.into(), token.into()])
	};
	let mut seats = Vec::new();
	for (session, entrance, nick) in [(session, &mine, "dana"), (&other, &theirs, "erin")] {
		seats.push(member(join(session, entrance, nick, "first").await.unwrap()));
	}
	// A later join on the same connection replaces the seat and its token, so
	// the earlier join's leave is stale and the later seat stays.
	let later = member(join(session, &mine, "dana", "second").await.unwrap());
	let stale = session.send(&mine, "leave", &["first".into()]).await.unwrap_err();
	assert_eq!(not_member(&stale), Some(FailureCode::NotRoomMember), "{stale}");
	session.send(&later, "membershipKind", &[]).await.unwrap();
	session.send(&mine, "leave", &["second".into()]).await.unwrap();
	assert!(session.send(&later, "membershipKind", &[]).await.is_err());
	other.send(&seats[1], "membershipKind", &[]).await.unwrap();
	let again = session.send(&mine, "leave", &["second".into()]).await.unwrap_err();
	assert_eq!(not_member(&again), Some(FailureCode::NotRoomMember), "{again}");
	other.send(&seats[1], "leave", &[]).await.unwrap();
	other.close(PendingWork::Cancel).await.unwrap();
	runtime.close(PendingWork::Cancel).await.unwrap();
}
