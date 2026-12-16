//! The bridge's channel gives up the seat a connection holds when that
//! connection calls `leave` on the channel's entrance, as a join that landed
//! unseen left it no seat reference. The leave is told when the connection
//! holds no seat, and it never ends another connection's seat.
use glowcap::{Argument, ConnectOptions, Locator, PendingWork, Ref, Runtime, RuntimeConfig, Session, tcp};
use rooms_application::failure::FailureCode;
use rooms_glowcap::client::binding_failure;
use std::{cell::RefCell, rc::Rc, time::Duration};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

/// An IRC server that welcomes the bridge and seats it in each channel it
/// joins, then keeps its line open.
async fn irc(listener: tokio::net::TcpListener) {
	let (socket, _) = listener.accept().await.unwrap();
	let mut socket = BufReader::new(socket);
	let (mut nick, mut line) = (String::new(), String::new());
	while socket.read_line(&mut line).await.unwrap_or(0) > 0 {
		let message = rooms_application::server::irc::protocol::parse_line(line.trim_end()).unwrap();
		let answer = match message.command.as_str() {
			"NICK" => {
				nick = message.params[0].clone();
				String::new()
			}
			"USER" => format!(":server 001 {nick} :welcome\r\n"),
			"JOIN" => format!(
				":{nick}!u@host JOIN {0}\r\n:server 366 {nick} {0} :end\r\n",
				message.params[0]
			),
			_ => String::new(),
		};
		line.clear();
		if socket.get_mut().write_all(answer.as_bytes()).await.is_err() {
			break;
		}
	}
}

#[tokio::test]
async fn an_entrance_leave_ends_only_the_callers_seat() {
	rooms_testing::local_set::run_within(Duration::from_secs(20), async {
		let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
		let irc_port = listener.local_addr().unwrap().port();
		let server = tokio::task::spawn_local(irc(listener));
		let config = super::Config::parse(
			[
				"--irc-realname=bridge bot; admin: alice".to_owned(),
				"--irc-host=127.0.0.1".to_owned(),
				format!("--irc-port={irc_port}"),
				"--tls=false".to_owned(),
				"--channel=#a".to_owned(),
				"--transport=tcp".to_owned(),
				"--bind=127.0.0.1".to_owned(),
			],
			|_| None,
		)
		.unwrap()
		.unwrap();
		let ready = Rc::new(RefCell::new(None));
		let announced = ready.clone();
		let notices = Rc::new(RefCell::new(Vec::new()));
		let heard = notices.clone();
		let (halt, halted) = tokio::sync::oneshot::channel::<()>();
		let bridge = tokio::task::spawn_local(super::run(
			config,
			Rc::new(move |notice| heard.borrow_mut().push(notice.to_string())),
			async {
				// tolerant: a dropped sender halts the bridge the same way.
				let _ = halted.await;
			},
			move |ready: &super::Ready| *announced.borrow_mut() = Some((ready.token.clone(), ready.room.clone())),
		));
		let (port, room) = loop {
			if let Some(ready) = ready.borrow_mut().take() {
				break ready;
			}
			tokio::task::yield_now().await;
		};
		let locator = Locator::bare(glowcap::TRANSPORT_TCP, &format!("127.0.0.1:{port}"));
		let mut runtimes = Vec::new();
		let mut sessions = Vec::new();
		for _ in 0..2 {
			let runtime = Runtime::open(RuntimeConfig::providers([tcp::provider(tcp::Config {
				profiles: tcp::Profiles::ALL,
				..Default::default()
			})]))
			.await
			.unwrap();
			sessions.push(runtime.connect(&locator, ConnectOptions::default()).await.unwrap());
			runtimes.push(runtime);
		}
		let mut entrances = Vec::new();
		for session in &sessions {
			let directory = session.fetch(rooms_application::directory::NAME).await.unwrap();
			entrances.push(entrance(
				session
					.send(&directory, "enter", &[room.as_str().into()])
					.await
					.unwrap(),
			));
		}
		let not_member = |refused: &glowcap::Error| binding_failure(refused).map(|failure| failure.code);
		let refused = sessions[1]
			.send(&entrances[1], "leave", &["first".into()])
			.await
			.unwrap_err();
		assert_eq!(not_member(&refused), Some(FailureCode::NotRoomMember), "{refused}");
		let mut seats = Vec::new();
		for ((session, entrance), nick) in sessions.iter().zip(&entrances).zip(["alice", "bob"]) {
			seats.push(seat(session, entrance, nick, "first").await);
		}
		// A later join on the same connection replaces the seat and its token,
		// so the earlier join's leave is stale and the later seat stays.
		let later = seat(&sessions[0], &entrances[0], "alice", "second").await;
		let stale = sessions[0]
			.send(&entrances[0], "leave", &["first".into()])
			.await
			.unwrap_err();
		assert_eq!(not_member(&stale), Some(FailureCode::NotRoomMember), "{stale}");
		sessions[0].send(&later, "membershipKind", &[]).await.unwrap();
		sessions[0]
			.send(&entrances[0], "leave", &["second".into()])
			.await
			.unwrap();
		assert!(sessions[0].send(&later, "membershipKind", &[]).await.is_err());
		assert!(sessions[0].send(&seats[0], "membershipKind", &[]).await.is_err());
		sessions[1].send(&seats[1], "membershipKind", &[]).await.unwrap();
		let again = sessions[0]
			.send(&entrances[0], "leave", &["second".into()])
			.await
			.unwrap_err();
		assert_eq!(not_member(&again), Some(FailureCode::NotRoomMember), "{again}");
		for session in sessions {
			session.close(PendingWork::Cancel).await.unwrap();
		}
		halt.send(()).unwrap();
		bridge.await.unwrap().unwrap();
		server.abort();
		for runtime in runtimes {
			runtime.close(PendingWork::Cancel).await.unwrap();
		}
		assert!(
			notices
				.borrow()
				.iter()
				.all(|notice| notice.starts_with("connection ended")),
			"{:?}",
			notices.borrow()
		);
	})
	.await;
}

fn entrance(value: Argument) -> Ref {
	match value {
		Argument::Reference(entrance) => entrance,
		other => panic!("expected an entrance, got {other:?}"),
	}
}

async fn seat(session: &Session, entrance: &Ref, nick: &str, join: &str) -> Ref {
	let inbox = session.spawn_owned(|_, _| Ok(Argument::Void)).unwrap();
	let answer = session
		.send(entrance, "subscribe", &[nick.into(), inbox.into(), join.into()])
		.await
		.unwrap();
	match answer {
		Argument::List(mut values) => self::entrance(values.remove(0)),
		other => panic!("expected a seat, got {other:?}"),
	}
}
