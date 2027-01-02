//! Filesystem-authorized local view of a Rooms session. The executable composes
//! this adapter with the peer. Neither the application nor session notices
//! depend on it. A failed observer leaves commands and other views available.
mod accesses;
mod acquisitions;
mod commands;
mod failure;
mod feed;
mod inbox;
mod invitations;
mod memory;
mod request;
mod worker;
pub use accesses::rights;
pub use failure::{CONFLICT, Failure};
use feed::Feed;
use futures_util::future::Either;
use rooms_application::content::session::workspace::Conversation;
use rooms_application::{content::session::custody, failure::Retry};
use serde_json::{Value, json};
use std::{cell::RefCell, path::PathBuf, rc::Rc, time::Duration};
use tokio::{
	io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
	net::{UnixListener, UnixStream},
	sync::{Notify, RwLock, RwLockReadGuard, RwLockWriteGuard, watch},
};
use worker::Read;

/// The longest a `tick` may wait for new events.
const MAX_TICK_WAIT_SECS: u64 = 30;

pub type Report = Rc<dyn Fn(Failure)>;

/// The longest request line a session reads, its newline included.
pub const MAX_REQUEST_BYTES: usize = 1024 * 1024;

pub struct Control {
	listener: UnixListener,
	path: PathBuf,
	feed: Rc<Feed>,
	observation: RefCell<Option<Observer>>,
	offers: RefCell<Option<Observer>>,
	storage: Option<worker::Owner>,
	report: Report,
	stop: Notify,
	commands: commands::Commands,
	acquisitions: acquisitions::Acquisitions,
	/// Terminal access commands observe an issue only after its control is
	/// saved and its access is active, or the issue has returned a failure.
	access: RwLock<()>,
}
// Only acquisition requests allocate a candidate box. Keeping the workspace
// candidate out of the enum avoids retaining its size in every socket request;
// execute moves it into bounded acquisition admission and releases the box.
// Tick's `after` watches journal changes; `after_id` pages retained events.
request::request! {
	enum RequestBody, verb = "verb" {
		Status => "status" {},
		Memory => "memory" { limit: Option<String> },
		Invitations => "invitations" { directory: String, mode: Option<String> },
		MemberStatus => "member-status" {},
		RegistrationReady => "registration-ready" { inbox: custody::FieldKey<custody::DirectoryInbox>, retry: bool },
		Locate => "locate" { locator: String },
		Tick => "tick" { #[serde(default)] wait: u64, #[serde(default)] after: Option<u64>, #[serde(default)] after_id: u64 },
		Ack => "ack" { ids: Vec<u64> },
		Command => "command" { id: String, base: u64, name: String, args: Vec<String> },
		ReleaseCommand => "release-command" { id: String },
		Acquire => "acquire" { id: String, request: Box<acquisitions::Request> },
		ReleaseAcquisition => "release-acquisition" { id: String },
		CommandResult => "command-result" { id: String, base: u64, name: String, args: Vec<String> },
		DirectoryRead => "directory-read" { id: String, peer: Option<String>, #[serde(default)] name: Option<String> },
		Resume => "resume" {},
		Stop => "stop" {},
		AccessIssue => "access-issue" { id: String, label: String, rights: String, #[serde(default)] allow: Vec<String> },
		AccessList => "access-list" {},
		AccessChange => "access-change" { id: String, change: crate::session::attached::Lifecycle },
		AccessRevokeEntry => "access-revoke-entry" { id: String, entry: rooms_application::content::session::workspace::Entry },
		AccessForget => "access-forget" { id: String },
		AccessShare => "access-share" { id: String },
	}
}

type AccessTurn<'a> = Either<RwLockWriteGuard<'a, ()>, RwLockReadGuard<'a, ()>>;

impl RequestBody {
	async fn access_turn<'a>(&self, access: &'a RwLock<()>) -> Option<AccessTurn<'a>> {
		match self {
			Self::AccessIssue { .. } => Some(Either::Left(access.write().await)),
			Self::AccessList {}
			| Self::AccessRevokeEntry { .. }
			| Self::AccessChange { .. }
			| Self::AccessForget { .. }
			| Self::AccessShare { .. } => Some(Either::Right(access.read().await)),
			_ => None,
		}
	}
}

async fn snapshot(app: &super::Local) -> Result<Value, Failure> {
	let s = app.workspace.snapshot().await.map_err(peer_failure)?;
	Ok(json!({"ok": true, "revision": s.revision.to_string(), "workspace": s.intent}))
}
// Project the local roster view before encoding the response. A member's drafts,
// private conversations and capability fields stay inside its own session.
fn member_status(conversations: &[Conversation], inbox: &Value) -> Value {
	let rooms: Vec<_> = conversations
		.iter()
		.filter_map(|conversation| match conversation {
			Conversation::Room(room) => Some(json!({"name":room.name,"joined":room.seat.is_some()})),
			Conversation::Direct(_) => None,
		})
		.collect();
	let gap = inbox["gap"]
		.as_object()
		.map(|failure| json!({"class":failure.get("class"),"retry":failure.get("retry")}));
	json!({"ok":true,"rooms":rooms,"inbox":{"remaining":inbox["remaining"],"gap":gap}})
}
fn peer_failure(error: rooms_glowcap::client::Error) -> Failure {
	if matches!(error, rooms_glowcap::client::Error::WorkspaceConflict) {
		return Failure::conflict(&error);
	}
	if let Some(failure) = error.admission_refusal() {
		return Failure::new(failure.code.wire(), failure.code.definition().retry, &error);
	}
	if let rooms_glowcap::client::Error::RefusedObservation(reason) = &error {
		if let Some(failure) = rooms_application::failure::Failure::parse(reason) {
			return Failure::new(failure.code.wire(), failure.code.definition().retry, reason);
		}
		return Failure::new("refused", Retry::AfterStateChange, reason);
	}
	if let rooms_glowcap::client::Error::Observation(reason) = &error {
		return Failure::uncertain(reason);
	}
	rooms_runtime::Error::peer(error).into()
}
struct Observer {
	stop: watch::Sender<bool>,
	task: tokio::task::JoinHandle<()>,
}
fn observe(feed: Rc<Feed>) -> Observer {
	let (stop, mut stopping) = watch::channel(false);
	let task = tokio::task::spawn_local(async move {
		loop {
			let delivery = tokio::select! {
				biased;
				_ = stopping.changed() => return,
				result = feed.app.activity.receive_after(&feed.app.host, rooms_platform::HostPlatform, feed.cursor.get(), true) => result,
			};
			let failure = match delivery {
				Ok(delivery) => {
					let recorded = async {
						// Events that left activity before the observer read
						// them are counted, like the rows a full inbox drops.
						if delivery.gap {
							let missed = delivery.cursor.saturating_sub(feed.cursor.get());
							feed.inbox.event(json!({"dropped": missed})).await?;
						}
						if delivery.unavailable {
							feed.inbox.event(json!({"unavailable":true})).await?;
						}
						if let Some(accepted) = delivery.event {
							feed.receive(delivery.cursor, accepted.event).await?;
						}
						Ok(())
					};
					match recorded.await {
						Ok(()) => {
							feed.cursor.set(delivery.cursor);
							continue;
						}
						Err(failure) => failure,
					}
				}
				Err(error) => Failure::uncertain(error),
			};
			*feed.failure.borrow_mut() = Some(failure);
			feed.inbox.wake();
			return;
		}
	});
	Observer { stop, task }
}
impl Control {
	pub async fn open(peer: &super::Peer, report: Report) -> Result<Self, Failure> {
		use std::os::unix::fs::FileTypeExt;
		let app = peer
			.local()
			.map_err(|error| Failure::new("closed", Retry::AfterStateChange, error))?;
		let state = &peer.state_directory;
		// Acquire this adapter's exclusive custody before touching its socket.
		let storage = worker::Owner::open(state.join("inbox")).await?;
		let invitations = match invitations::Invitations::open(state) {
			Ok(policy) => policy,
			Err(error) => {
				storage.close().await?;
				return Err(error);
			}
		};
		let path = state.join("control.sock");
		let prepared = async {
			match tokio::fs::symlink_metadata(&path).await {
				Ok(metadata) if metadata.file_type().is_socket() => tokio::fs::remove_file(&path).await?,
				Ok(_) => return Err(Failure::invalid("control.sock exists and is not a socket")),
				Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
				Err(e) => return Err(e.into()),
			}
			Ok::<_, Failure>(())
		}
		.await;
		if let Err(error) = prepared {
			if let Err(cleanup) = storage.close().await {
				report(cleanup);
			}
			return Err(error);
		}
		let listener = match UnixListener::bind(&path) {
			Ok(listener) => listener,
			Err(error) => {
				storage.close().await?;
				return Err(error.into());
			}
		};
		let feed = Rc::new(Feed::new(app, storage.worker.clone(), invitations));
		let observation = observe(feed.clone());
		let offers = invitations::observe(feed.clone(), report.clone());
		Ok(Self {
			listener,
			path,
			feed,
			observation: RefCell::new(Some(observation)),
			offers: RefCell::new(Some(offers)),
			storage: Some(storage),
			report,
			stop: Notify::new(),
			commands: commands::Commands::default(),
			acquisitions: acquisitions::Acquisitions::default(),
			access: RwLock::new(()),
		})
	}
	async fn inbox(&self, view: Read) -> Result<Value, Failure> {
		let failure = self.feed.failure.borrow_mut().take();
		if let Some(error) = failure {
			self.feed.inbox.gap(error).await?;
		}
		let result = self.feed.inbox.read(view).await?;
		if !result["gap"].is_null() {
			self.detach().await;
		}
		Ok(result)
	}
	async fn execute(&self, request: RequestBody) -> Result<Value, Failure> {
		let _access_turn = request.access_turn(&self.access).await;
		let app = &self.feed.app;
		match request {
			RequestBody::Acquire { id, request } => {
				self.acquisitions.submit(app, &id, *request).await?;
				Ok(json!({"ok":true,"acquisition":id}))
			}
			RequestBody::ReleaseAcquisition { id } => {
				self.acquisitions.release(&id).await?;
				Ok(json!({"ok":true}))
			}
			RequestBody::CommandResult { id, base, name, args } => {
				let command = app
					.workspace
					.prepare_command(&id, base, &name, &args)
					.await
					.map_err(peer_failure)?;
				let data = command.result_text().await.map_err(peer_failure)?;
				Ok(json!({"ok":true,"result":serde_json::from_str::<Value>(&data)?,
					"adopted":command.adopted().await.map_err(peer_failure)?}))
			}
			RequestBody::DirectoryRead { id, peer, name } => {
				let reader = app.workspace.directory_reader(&id).await.map_err(peer_failure)?;
				let registration = match peer {
					Some(peer) => Some(
						reader
							.member_registration(&peer)
							.await
							.map_err(peer_failure)?
							.as_str()
							.to_owned(),
					),
					None => None,
				};
				// A name lookup also finds a dormant managed room, so it can tell
				// a caller whether the public name is already claimed.
				let rooms = match name {
					Some(name) => Some(reader.named_rooms(&name).await.map_err(peer_failure)?),
					None => None,
				};
				Ok(
					json!({"ok":true,"location":reader.advertised_location().await.map_err(peer_failure)?,
					"rooms":rooms,"registration":registration}),
				)
			}
			RequestBody::ReleaseCommand { id } => {
				self.commands.release(&id).await?;
				Ok(json!({"ok": true}))
			}
			RequestBody::RegistrationReady { inbox, retry } => {
				let ready = app.registrations.ready(inbox, retry).map_err(|error| {
					if error.refused_nickname() {
						// This command can start a fresh registration after the name frees.
						Failure::new(
							rooms_application::failure::FailureCode::NickTaken.wire(),
							Retry::AfterStateChange,
							error,
						)
					} else {
						error.into()
					}
				})?;
				Ok(json!({"ok":true, "ready":ready}))
			}
			RequestBody::Invitations { directory, mode } => {
				self.feed.invitations.configure(app, &directory, mode.as_deref()).await
			}
			RequestBody::MemberStatus {} => {
				let snapshot = app.workspace.snapshot().await.map_err(peer_failure)?;
				let inbox = self.inbox(Read::Health).await?;
				Ok(member_status(snapshot.intent.conversations.as_slice(), &inbox))
			}
			RequestBody::Memory { limit } => memory::execute(&app.host, app.startup_limit, limit.as_deref()),
			RequestBody::Status {} => {
				let mut result = snapshot(app).await?;
				let inbox = self.inbox(Read::Health).await?;
				result["inbox"] = json!({"remaining": inbox["remaining"], "gap": inbox["gap"]});
				Ok(result)
			}
			RequestBody::Locate { locator } => {
				let address = rooms_glowcap::routes::Address::directory(&locator)
					.map_err(Failure::invalid)?
					.ok_or_else(|| Failure::invalid("invalid directory locator"))?;
				let route = rooms_glowcap::routes::locator(&address.address)
					.ok_or_else(|| Failure::invalid("invalid directory route"))?;
				let uri = glowcap::format_sturdyref(
					&route,
					rooms_application::directory::NAME.as_bytes(),
					glowcap::CaptpVersion::V1_0,
				)
				.map_err(Failure::invalid)?;
				Ok(
					json!({"ok": true, "id": address.authority, "locator": address.address, "uri":uri, "transport": address.transport}),
				)
			}
			RequestBody::Tick { wait, after, after_id } => {
				if wait > MAX_TICK_WAIT_SECS {
					return Err(Failure::invalid(format!(
						"wait must be 0..{MAX_TICK_WAIT_SECS} seconds"
					)));
				}
				let deadline = tokio::time::Instant::now() + Duration::from_secs(wait);
				let mut updates = self.feed.inbox.updates();
				loop {
					let pending = self.inbox(Read::PageAfter(after_id)).await?;
					let changed = after.is_some_and(|cursor| pending["cursor"].as_u64() != Some(cursor));
					if changed
						|| pending["pending"].as_array().is_some_and(|rows| !rows.is_empty())
						|| !pending["gap"].is_null()
						|| tokio::time::Instant::now() >= deadline
					{
						return Ok(pending);
					}
					tokio::select! {
						result = updates.changed() => result.map_err(Failure::uncertain)?,
						_ = tokio::time::sleep_until(deadline) => {},
					}
				}
			}
			RequestBody::Ack { ids } => self.feed.ack(ids).await,
			RequestBody::Resume {} => {
				self.inbox(Read::Health).await?;
				app.workspace.resynchronize_discovery().await.map_err(peer_failure)?;
				self.feed.inbox.resume().await?;
				if self.observation.borrow().is_none() {
					*self.observation.borrow_mut() = Some(observe(self.feed.clone()));
				}
				Ok(json!({"ok": true, "observing": true, "notice": "listening resumed; directory snapshots requested"}))
			}
			RequestBody::Stop {} => Ok(json!({"ok": true})),
			RequestBody::AccessIssue {
				id,
				label,
				rights,
				allow,
			} => accesses::issue(app, &id, &label, &rights, &allow).await,
			RequestBody::AccessList {} => accesses::list(app).await,
			RequestBody::AccessChange { id, change } => accesses::change(app, &id, change).await,
			RequestBody::AccessRevokeEntry { id, entry } => accesses::revoke_entry(app, &id, entry).await,
			RequestBody::AccessForget { id } => accesses::forget(app, &id).await,
			RequestBody::AccessShare { id } => accesses::share(app, &id).await,
			RequestBody::Command { id, base, name, args } => {
				let status = self.commands.submit(&app.workspace, &id, base, &name, &args).await?;
				Ok(json!({"ok": true, "operation": id, "status":status.wire()}))
			}
		}
	}
	async fn connection(&self, stream: UnixStream) -> Result<(), Failure> {
		let (read, mut write) = stream.into_split();
		let mut read = BufReader::new(read);
		let mut bytes = Vec::new();
		loop {
			let available = read.fill_buf().await?;
			if available.is_empty() {
				if bytes.is_empty() {
					return Ok(());
				} // A connect-only readiness probe.
				return Err(Failure::invalid("incomplete control request"));
			}
			let end = available.iter().position(|b| *b == b'\n');
			let count = end.map_or(available.len(), |i| i + 1);
			if bytes.len() + count > MAX_REQUEST_BYTES {
				return Err(Failure::exhausted("control request exceeds 1 MiB"));
			}
			bytes.extend_from_slice(&available[..count]);
			read.consume(count);
			if end.is_some() {
				break;
			}
		}
		let mut stop = false;
		let result = match serde_json::from_slice(&bytes) {
			Ok(request) => {
				stop = matches!(request, RequestBody::Stop {});
				self.execute(request).await
			}
			Err(error) => Err(error.into()),
		};
		let response = result.unwrap_or_else(|error| error.response());
		let mut bytes = serde_json::to_vec(&response)?;
		bytes.push(b'\n');
		write.write_all(&bytes).await?;
		if stop {
			self.stop.notify_one();
		}
		Ok(())
	}
	pub async fn serve(&self, halt: impl std::future::Future<Output = ()>) {
		use futures_util::{StreamExt, stream::FuturesUnordered};
		let mut clients = FuturesUnordered::new();
		let mut accepting = true;
		tokio::pin!(halt);
		loop {
			tokio::select! {
				_ = &mut halt => break,
				_ = self.stop.notified() => break,
				accepted = self.listener.accept(), if accepting && clients.len() < 8 => match accepted {
					Ok((stream, _)) => clients.push(tokio::time::timeout(Duration::from_secs(35), self.connection(stream))),
					Err(error) => {
						(self.report)(error.into());
						// Only the socket is unavailable; the peer still serves
						// its rooms and attached views until external shutdown.
						accepting = false;
					}
				},
				Some(result) = clients.next(), if !clients.is_empty() => match result {
					Ok(Ok(())) => {},
					Ok(Err(error)) => (self.report)(error),
					Err(error) => (self.report)(Failure::uncertain(error)),
				},
			}
		}
		self.detach().await;
	}
	async fn detach(&self) {
		let observer = self.observation.borrow_mut().take();
		if let Some(observer) = observer {
			observer.stop.send_replace(true);
			if let Err(error) = observer.task.await {
				(self.report)(Failure::uncertain(error));
			}
		}
	}
	/// Drain callback and command use of the Host while retaining the control
	/// socket and journal lease through the peer's managed-store retirement.
	pub async fn drain(&self) -> Result<(), Failure> {
		let offers = self.offers.borrow_mut().take();
		if let Some(offers) = offers {
			offers.stop.send_replace(true);
			offers.task.await.map_err(Failure::uncertain)?;
		}
		self.acquisitions.close().await?;
		self.commands.close().await?;
		self.detach().await;
		Ok(())
	}
	pub async fn close(&mut self) -> Result<(), Failure> {
		self.drain().await?;
		let failed = self.feed.failure.borrow_mut().take();
		let gap = match failed {
			Some(error) => self.feed.inbox.gap(error).await,
			None => Ok(()),
		};
		// The retired journal still owns its directory lease. Hold it through
		// unlink so an old close cannot delete a replacement listener's socket.
		let Some(storage) = self.storage.take() else {
			return Ok(());
		};
		let storage = storage.close().await;
		let socket = if storage.is_ok() {
			tokio::fs::remove_file(&self.path).await.map_err(Failure::from)
		} else {
			Ok(())
		};
		let storage = storage.map(drop);
		let mut failures = Vec::new();
		for result in [gap, storage, socket] {
			if let Err(error) = result {
				(self.report)(error.clone());
				failures.push(error.to_string());
			}
		}
		if failures.is_empty() {
			Ok(())
		} else {
			Err(Failure::uncertain(failures.join("; ")))
		}
	}
}

#[cfg(test)]
mod tests;
