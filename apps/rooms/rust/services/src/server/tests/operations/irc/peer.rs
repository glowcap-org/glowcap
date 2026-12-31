//! A small IRC server for the service scenarios. It registers any nick but
//! "taken", which it refuses once the scenario says so, and "ghost" after the
//! first time, as when a closed connection still holds its nick. It reports
//! each message it is sent.
use super::cap;
use glowcap::Session;
use std::{cell::RefCell, rc::Rc};
use tokio::{
	io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
	sync::{Notify, mpsc, oneshot},
};

/// Every command read, with the nick that sent it.
type Wire = Rc<RefCell<Vec<(String, String, Vec<String>)>>>;

pub(super) struct Peer {
	pub port: u16,
	pub heard: mpsc::Receiver<(String, Vec<String>)>,
	/// "taken" asked to register and waits for `reject`.
	pub attempted: mpsc::Receiver<()>,
	pub reject: Rc<Notify>,
	pub wire: Wire,
	stop: oneshot::Sender<()>,
	task: tokio::task::JoinHandle<()>,
}

impl Peer {
	/// Bridge this server's `#a` as `net/#a` through the gateway `swiss` opens.
	pub async fn bridge(&self, session: &Session, swiss: &str) {
		let gateway = session.fetch(swiss).await.unwrap();
		let choice = serde_json::json!({
			"name": "net", "host": "127.0.0.1", "port": self.port.to_string(),
			"nick": "feed", "realname": "Rooms bridge bot; admin: fixture-admin", "tls": "off"
		});
		session
			.send(&gateway, "openConnection", &[choice.to_string().into()])
			.await
			.unwrap();
		let network = cap(session.send(&gateway, "connection", &["net".into()]).await.unwrap());
		session
			.send(&network, "addLease", &[r#"{"channel":"a","permission":"on"}"#.into()])
			.await
			.unwrap();
	}
	pub async fn stop(self) {
		self.stop.send(()).unwrap();
		self.task.await.unwrap();
	}
}

pub(super) async fn start() -> Peer {
	let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
	let port = listener.local_addr().unwrap().port();
	let (said, heard) = mpsc::channel(32);
	let wire: Wire = Rc::new(RefCell::new(Vec::new()));
	let observed = wire.clone();
	let (registering, attempted) = mpsc::channel(2);
	let reject = Rc::new(Notify::new());
	let rejection = reject.clone();
	let (stop, mut stopping) = oneshot::channel::<()>();
	let task = tokio::task::spawn_local(async move {
		let mut clients = tokio::task::JoinSet::new();
		loop {
			tokio::select! {
				_ = &mut stopping => break,
				accepted = listener.accept() => {
					let (socket, _) = accepted.unwrap();
					let said = said.clone();
					let wire = observed.clone();
					let (registering, reject) = (registering.clone(), rejection.clone());
					clients.spawn_local(async move {
						let mut socket = BufReader::new(socket);
						let mut nick = String::new();
						loop {
							let mut line = String::new();
							if socket.read_line(&mut line).await.unwrap_or(0) == 0 { break; }
							let message = rooms_application::server::irc::protocol::parse_line(line.trim_end()).unwrap();
							let answer = match message.command.as_str() {
								"NICK" => { nick = message.params[0].clone(); String::new() },
								"USER" if nick == "taken" || (nick == "ghost" && wire.borrow().iter().any(|(who, verb, _)| who == "ghost" && verb == "USER")) => {
									registering.send(()).await.unwrap();
									reject.notified().await;
									format!(":server 433 * {nick} :nickname in use\r\n")
								},
								"USER" => format!(":server 001 {nick} :welcome\r\n"),
								"JOIN" => format!(":{nick}!u@host JOIN {}\r\n:server 366 {nick} {} :end\r\n", message.params[0], message.params[0]),
								"PART" => format!(":{nick}!u@host PART {}\r\n", message.params[0]),
								"PRIVMSG" => { said.send((nick.clone(), message.params.clone())).await.unwrap(); String::new() },
								_ => String::new(),
							};
							wire.borrow_mut().push((nick.clone(), message.command.clone(), message.params.clone()));
							if !answer.is_empty() && socket.get_mut().write_all(answer.as_bytes()).await.is_err() { break; }
						}
					});
				}
				Some(result) = clients.join_next(), if !clients.is_empty() => { result.unwrap(); }
			}
		}
		while let Some(result) = clients.join_next().await {
			result.unwrap();
		}
	});
	Peer {
		port,
		heard,
		attempted,
		reject,
		wire,
		stop,
		task,
	}
}
