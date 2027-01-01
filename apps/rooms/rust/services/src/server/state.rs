//! The one owner every connection's verbs share: the policies, the live
//! sessions by connection id, the clock the policies' windows are measured
//! on, the listener seats, the trouble journal, and the queue of work that
//! must run outside a turn. Applying a policy's effects is the only place a
//! capability is told, given back, or rejected, so every verb performs
//! effects the same way.
use super::{
	notice::{Notice, Report},
	operations::listeners::Registry,
};
use glowcap::{Argument, Host, Locator, Ref, Session};
use rooms_application::{
	directory::{Cursor, PublicationKind, RoomInfo, Shape, registration::Id, wire},
	room::{authority::Kind, inbox::NOTIFY},
	server::{
		directory::{Directory, Dropped, Effects, Notice as MemberNotice, Route, Tell},
		links::Authority,
		operations::{journal::Journal, operator::revision::Revision},
		peering::Foreign,
		rooms::{self, Rooms},
	},
};
use rooms_glowcap::Arguments;
use std::{cell::RefCell, collections::BTreeMap, future::Future, pin::Pin, rc::Rc};
use tokio::{sync::mpsc, time::Instant};

pub(super) type Policy = Directory<u64, Ref>;
pub(super) type Shared = Rc<RefCell<State>>;

/// Work the serving loop runs on the policies' behalf, outside any turn.
/// The channel is bounded by `WORK_LIMIT`. A verb whose work cannot be
/// queued is refused, so a flood parks at the caller rather than in memory.
pub(super) enum Work {
	/// Deliver an offer to its target's signaling inbox. Once the target has
	/// taken it, tell the originator `accepted`.
	Offer {
		id: String,
		target: Route<u64, Ref>,
		sdp: String,
		/// The key the originator's connection proved, if any.
		from: Option<String>,
		originator: u64,
		reply: Ref,
	},
	/// A deferred answer that waits on something the loop owns: a blob's
	/// bytes, a link's persistence.
	Task(Pin<Box<dyn Future<Output = ()>>>),
}

/// How many tasks the serving loop runs at once, and how many more the channel
/// queues behind them: blob reads, deliveries, and the tasks a listener keeps
/// for as long as it serves. A held introduction takes none of them, because
/// `introductions::Pending` bounds and runs its own.
pub(super) const WORK_LIMIT: usize = 256;

/// One accepted connection: its session view, the durable identity it
/// proved, if any, by which two connections are one peer, and the id an
/// operator names it by.
struct Connection {
	session: Session,
	files: super::files::Capabilities,
	claimant: Option<String>,
	subject: super::admission::Subject,
	data_admitted: bool,
	operator_id: String,
	/// The room presence last stated on the live trace for this session:
	/// the nick of its membership, or none. Stated again only when it
	/// changes, so a line said in a room is not a fresh claim.
	presence: RefCell<Option<String>>,
	/// The locator the Host embeds in handoffs of this session's exports, as
	/// the last committed registration claimed it. A refused one restores it.
	handoff_locator: Option<Locator>,
}

/// What answers one held operator ask: the revision told.
pub type Wake = tokio::sync::oneshot::Sender<u64>;

/// Answer every ask a word woke.
pub fn wake(woken: rooms_application::server::operations::operator::revision::Woken<Wake>) {
	for waiter in woken.waiters {
		// tolerant: an ask that gave up as the word came is answered that
		// nothing moved, and asks again holding the revision it still has.
		let _ = waiter.send(woken.revision);
	}
}

/// One accepted session as an operator inventory reads it.
pub(super) struct SessionFace {
	pub id: String,
	pub transport: String,
	pub nick: String,
	pub connection: u64,
}

pub(super) struct State {
	pub admission: super::admission::Admission,
	pub policy: Policy,
	pub introductions: super::introductions::Pending,
	pub rooms: Rooms<u64, Ref>,
	pub irc: super::irc::Runtime,
	/// The durable authority as last installed. The loop's authority worker
	/// is the one writer.
	pub authority: Authority,
	pub authority_writer: super::authority::queue::Handle,
	/// The durable names published for that authority.
	pub links: super::authority::Links,
	pub listeners: Registry,
	pub operations: super::operations::document::Handle,
	/// The boot listener, for re-selecting the announced location after a
	/// runtime listener took the selection.
	pub boot_listener: Option<Rc<rooms_platform::serving::Listener>>,
	/// Failures that had no caller left to answer, for an operator to read.
	/// A cell, because every report writes it and reports come from shared
	/// borrows.
	pub journal: RefCell<Journal>,
	/// The operator's revision and the asks held until it moves, moved by
	/// every change an inventory reads. A cell for the same reason as the
	/// journal.
	pub operator: RefCell<Revision<u64, Wake>>,
	/// The answer of each held operator ask. Every task ends within
	/// `HOLD_MS`, the revision bounds how many are held, and the serving
	/// loop and the next ask join those that ended.
	pub operator_asks: tokio::task::JoinSet<()>,
	/// Rooms other directories publish here.
	pub foreign: Foreign<u64, Ref>,
	/// What each pending publication's lease waits on, by publication id.
	pub peering_ready: BTreeMap<String, tokio::sync::watch::Sender<super::operations::peering::Outcome>>,
	connections: BTreeMap<u64, Connection>,
	next: u64,
	start: Instant,
	/// A verb can move a deadline while the serving loop sleeps. Coalesced
	/// notifications make it read them again.
	pub deadlines: Rc<tokio::sync::Notify>,
	/// The work queue. A verb reserves its seat here before it commits
	/// anything that depends on the work happening.
	pub work: mpsc::Sender<Work>,
	/// Serializes kept-line writes and the authority writer’s room erases.
	pub history: Option<mpsc::Sender<super::history::Job>>,
	/// The history directory while retention is off. Its kept files stay, and
	/// Forget asks it for a room only such a file remembers.
	pub idle_history: Option<std::path::PathBuf>,
	report: Report,
	pub host: Host,
	pub locator: Locator,
	/// What `advertisedLocation` answers a caller without a route: the boot
	/// listener's own locator.
	pub location: String,
	shared: std::rc::Weak<RefCell<State>>,
}

impl State {
	#[allow(clippy::too_many_arguments)]
	pub fn new(
		host: Host,
		authority: Authority,
		authority_writer: super::authority::queue::Handle,
		rooms: Rooms<u64, Ref>,
		listeners: Registry,
		operations: super::operations::document::Handle,
		work: mpsc::Sender<Work>,
		history: Option<mpsc::Sender<super::history::Job>>,
		report: Report,
		admission: rooms_application::admission::Settings,
	) -> Self {
		Self {
			admission: super::admission::Admission::new(admission),
			policy: Policy::default(),
			introductions: Default::default(),
			rooms,
			irc: Default::default(),
			authority,
			authority_writer,
			links: Default::default(),
			listeners,
			operations,
			boot_listener: None,
			journal: RefCell::new(Journal::default()),
			operator: RefCell::new(Revision::default()),
			operator_asks: tokio::task::JoinSet::new(),
			foreign: Foreign::default(),
			peering_ready: BTreeMap::new(),
			connections: BTreeMap::new(),
			next: 0,
			start: Instant::now(),
			deadlines: Rc::new(tokio::sync::Notify::new()),
			work,
			history,
			idle_history: None,
			report,
			host,
			locator: glowcap::tcp::locator("127.0.0.1", 0),
			location: String::new(),
			shared: std::rc::Weak::new(),
		}
	}
	/// The boot listener opened: this is the locator the server announces. A
	/// locator that cannot be written as a URI is refused rather than announced
	/// as an empty location.
	pub fn set_location(&mut self, locator: Locator) -> Result<(), glowcap::Error> {
		self.location = glowcap::format_locator_uri(&locator)?;
		self.locator = locator;
		Ok(())
	}
	/// Milliseconds since the peer started: the clock the policies' windows
	/// are measured on.
	pub fn now(&self) -> u64 {
		u64::try_from(self.start.elapsed().as_millis()).unwrap_or(u64::MAX)
	}
	/// When `at`, a value of `now`, falls on the loop's clock.
	pub fn instant(&self, at: u64) -> Instant {
		self.start + std::time::Duration::from_millis(at)
	}
	/// Milliseconds since the Unix epoch, the timestamp kept lines carry.
	pub fn wall_clock() -> u64 {
		std::time::SystemTime::now()
			.duration_since(std::time::UNIX_EPOCH)
			.map(|since| u64::try_from(since.as_millis()).unwrap_or(u64::MAX))
			.unwrap_or(0)
	}
	/// File a session once, whether its first turn or the accept loop arrives
	/// first. Both paths must share the same policy owner and cleanup.
	pub fn admit(&mut self, session: Session) -> u64 {
		if let Some(id) = self.connection_of(&session) {
			return id;
		}
		let id = self.next;
		self.next += 1;
		let claimant = rooms_glowcap::routes::proved_host(&session).ok().flatten();
		let mut entropy = [0u8; 16];
		if let Err(cause) = rooms_platform::entropy::fill(&mut entropy) {
			// A connection id an operator can still act on; the failure is
			// theirs to read.
			self.report(Notice::Trouble {
				source: "minting a session id".into(),
				reason: cause.to_string(),
			});
			entropy[8..].copy_from_slice(&id.to_be_bytes());
		}
		self.connections.insert(
			id,
			Connection {
				subject: super::admission::Subject::new(claimant.as_deref(), id),
				data_admitted: false,
				session,
				files: Default::default(),
				claimant,
				operator_id: Id::from_entropy(entropy).as_str().into(),
				presence: RefCell::new(None),
				handoff_locator: None,
			},
		);
		self.changed();
		id
	}
	pub fn admission_context(&self, connection: u64) -> Result<(super::admission::Subject, bool, bool), String> {
		let held = self.connections.get(&connection).ok_or("caller connection has ended")?;
		Ok((held.subject, held.claimant.is_some(), held.data_admitted))
	}
	pub fn mark_data_admitted(&mut self, connection: u64) {
		if let Some(held) = self.connections.get_mut(&connection) {
			held.data_admitted = true;
		}
	}
	/// The durable key this connection proved, when it proved one.
	pub fn claimant(&self, connection: u64) -> Option<&str> {
		self.connections.get(&connection)?.claimant.as_deref()
	}
	pub fn session(&self, connection: u64) -> Option<&Session> {
		self.connections.get(&connection).map(|held| &held.session)
	}
	/// What draws a notice for this connection, from the files it already holds.
	pub(super) fn minter(&self, connection: u64) -> Option<super::files::Minter<'_>> {
		let held = self.connections.get(&connection)?;
		Some(super::files::Minter::connected(self, &held.session, &held.files))
	}
	pub fn file_capabilities(&self, session: &Session) -> Option<&super::files::Capabilities> {
		self.connections
			.values()
			.find(|held| held.session.same_session(session))
			.map(|held| &held.files)
	}
	/// The handoff locator `register` last committed for `connection`.
	pub(super) fn handoff_locator(&mut self, connection: u64) -> Option<&mut Option<Locator>> {
		self.connections
			.get_mut(&connection)
			.map(|held| &mut held.handoff_locator)
	}
	/// The connection `session` is served over. A room reference crosses
	/// connections, so the calling session names the caller, not the session
	/// the reference was minted on.
	pub fn connection_of(&self, session: &Session) -> Option<u64> {
		self.connections
			.iter()
			.find(|(_, held)| held.session.same_session(session))
			.map(|(id, _)| *id)
	}
	/// The connection an operator id names.
	pub fn connection_by_operator_id(&self, id: &str) -> Option<u64> {
		self.connections
			.iter()
			.find(|(_, held)| held.operator_id == id)
			.map(|(connection, _)| *connection)
	}
	/// What a seating changes and reads, borrowed apart so nothing is
	/// copied, and the durable identity each connection proved.
	pub fn seating<'a>(
		&'a mut self,
	) -> (
		&'a mut Rooms<u64, Ref>,
		&'a mut Policy,
		&'a Authority,
		impl Fn(u64) -> Option<&'a str> + 'a,
	) {
		let connections = &self.connections;
		let claimant = move |id: u64| connections.get(&id).and_then(|held| held.claimant.as_deref());
		(&mut self.rooms, &mut self.policy, &self.authority, claimant)
	}
	/// Every accepted session as the inventories read it: a closing session
	/// says so in place of its transport.
	pub fn session_faces(&self) -> impl Iterator<Item = SessionFace> + '_ {
		self.connections.iter().map(|(connection, held)| SessionFace {
			id: held.operator_id.clone(),
			transport: if held.session.is_open() {
				held.session.transport_name().unwrap_or_else(|_| "closing".into())
			} else {
				"closing".into()
			},
			nick: self.policy.registered_nick(*connection).unwrap_or("").into(),
			connection: *connection,
		})
	}
	/// The connection ended: both policies withdraw everything it held, and
	/// the effects go to the connections still here.
	pub fn closed(&mut self, connection: u64) {
		if !self.connections.contains_key(&connection) {
			return;
		}
		self.introductions.closed(connection);
		super::irc::departed(self, connection);
		let effects = self.policy.connection_closed(connection);
		let rooms = self.rooms.connection_closed(connection, self.now());
		self.forget_foreign_from(connection);
		self.connections.remove(&connection);
		self.operator.borrow_mut().closed(connection);
		self.apply(effects);
		self.apply_rooms(rooms);
	}
	/// Every room the directory lists: its own, then the foreign ones, then
	/// the bridged channels.
	pub fn listed(&self) -> impl Iterator<Item = RoomInfo> + '_ {
		self.listed_after(None).map(|(_, room)| room)
	}
	/// The listing walk a page cursor resumes: each row with the key its
	/// source holds it under, in listing order, starting strictly after the
	/// cursor. Each source walks its own index from the key, so a page costs
	/// its rows, not the rows before them. The bridged channels are collected
	/// because they live behind a borrow this call cannot hand out.
	pub fn listed_after<'a>(&'a self, after: Option<&'a Cursor>) -> impl Iterator<Item = (String, RoomInfo)> + 'a {
		let own = |(key, room): (&str, RoomInfo)| (key.to_owned(), room);
		let from = move |kind| Cursor::start(after, kind);
		from(PublicationKind::Local)
			.into_iter()
			.flat_map(move |key| self.rooms.listed_after(key))
			.map(own)
			.chain(
				from(PublicationKind::Foreign)
					.into_iter()
					.flat_map(move |key| self.foreign.listed_after(key))
					.map(own),
			)
			.chain(
				from(PublicationKind::Bridge)
					.into_iter()
					.flat_map(move |key| self.irc.core.borrow().listed_after(key).map(own).collect::<Vec<_>>()),
			)
	}
	/// Report a failure with no caller left to answer: the operator hears
	/// it, and the journal keeps it for the inventories.
	pub fn report(&self, notice: Notice) {
		self.journal.borrow_mut().note(notice.source(), &notice.reason());
		(self.report)(notice);
		self.changed();
	}
	/// Something an operator inventory reads changed: the revision moves,
	/// and every held ask it passed is answered unless a hold is coalescing
	/// the word.
	pub fn changed(&self) {
		self.deadlines.notify_one();
		let woken = self.operator.borrow_mut().note();
		wake(woken);
	}
	pub fn reporter(&self) -> Report {
		self.report.clone()
	}
	/// The shared handle actors capture, once the owner is shared.
	pub fn shared(&self) -> Shared {
		#[expect(
			clippy::expect_used,
			reason = "`share` stores the handle before any actor can call `shared`"
		)]
		self.shared
			.upgrade()
			.expect("the state is shared for as long as any actor can call it")
	}
	pub fn share(shared: &Shared) {
		shared.borrow_mut().shared = Rc::downgrade(shared);
	}
	/// A seat in the work queue, or the busy refusal when it is full. A verb
	/// whose answer comes later takes its seat before it charges the verb's
	/// allowance or changes anything, so that refusal has spent neither.
	pub fn reserve(&self) -> Result<mpsc::OwnedPermit<Work>, String> {
		self.work.clone().try_reserve_owned().map_err(|refused| match refused {
			mpsc::error::TrySendError::Full(_) => super::answer::work_busy(),
			mpsc::error::TrySendError::Closed(_) => "the server is closing".into(),
		})
	}
	/// The identity route across every listener this server holds, or
	/// `None` while one listener is the whole of it.
	pub fn identity_route(&self) -> Option<Locator> {
		let locators: Vec<String> = self
			.listeners
			.locators()
			.into_iter()
			.map(|(_, locator)| locator)
			.collect();
		let key = self.host.designator().ok()?;
		rooms_glowcap::routes::identity_route(&key, &locators)
	}
	/// The location this server announces and `advertisedLocation` answers a
	/// peer that speaks routes: the identity route across its listeners, else
	/// the announced listener's locator.
	pub fn advertised(&self) -> String {
		self.identity_route()
			.and_then(|route| glowcap::format_locator_uri(&route).ok())
			.unwrap_or_else(|| self.location.clone())
	}
	/// The location a caller is advertised: the identity route across every
	/// listener when the caller negotiated the route vocabulary, else the
	/// listener its own connection came in through, else the announced one.
	pub fn advertised_locator(&self, caller: Option<&Session>) -> Locator {
		let Some(caller) = caller else {
			return self.locator.clone();
		};
		let profile = caller.profile().ok();
		let routes_spoken = profile.as_ref().is_some_and(|profile| {
			profile.captp_version == glowcap::CaptpVersion::Next
				&& profile.features.contains(glowcap::FeatureSet::MULTI_LOCATION)
		});
		if routes_spoken && let Some(route) = self.identity_route() {
			return route;
		}
		let transport = caller.transport_name().ok();
		let announced = self.listeners.seats.announced();
		self.listeners
			.locators()
			.into_iter()
			.find(|(held, _)| Some(held.name()) == transport.as_deref())
			// The announced seat answers the complete locator the server
			// printed, profile hints and all; a runtime seat its own locator.
			.filter(|(_, locator)| locator != announced)
			.and_then(|(_, locator)| rooms_glowcap::routes::locator(&locator))
			.unwrap_or_else(|| self.locator.clone())
	}
	/// The sturdyref a durable name answers to at this server, for the
	/// session whose turn is running, or at the announced listener.
	pub fn link(&self, swiss: &str) -> Result<String, String> {
		let caller = glowcap::current_session().ok().flatten();
		self.link_for(swiss, caller.as_ref())
	}
	/// A durable reply uses its retained caller after the originating turn ends.
	pub fn link_for(&self, swiss: &str, caller: Option<&Session>) -> Result<String, String> {
		let locator = self.advertised_locator(caller);
		glowcap::format_sturdyref(&locator, swiss.as_bytes(), glowcap::CaptpVersion::V1_0).map_err(|e| e.to_string())
	}
	/// The published moderator or manager sturdyref for `name`, routed for
	/// `caller` or, with none, for the session whose turn is running.
	pub fn held_link(&self, kind: Kind, name: &str, caller: Option<&Session>) -> Option<String> {
		let swiss = self.links.swiss(kind, name)?;
		let current = caller
			.is_none()
			.then(|| glowcap::current_session().ok().flatten())
			.flatten();
		// tolerant: a link that stands but cannot be routed for this caller
		// shows as none.
		self.link_for(swiss, caller.or(current.as_ref())).ok()
	}
	/// Perform everything one directory verb asked for: notices first,
	/// then what goes back, the same order the room effects keep.
	pub fn apply(&self, effects: Effects<u64, Ref>) {
		if effects
			.events
			.iter()
			.any(|event| matches!(event, rooms_application::directory::Event::Member { .. }))
		{
			self.introductions.revalidate(&self.policy);
		}
		for offered in effects.offered {
			self.introductions.offered(&offered);
		}
		for tell in effects.tells {
			self.tell_member(&tell);
		}
		self.announce(&effects.events);
		for dropped in effects.dropped {
			self.reject(dropped);
		}
		for release in effects.releases {
			self.give_back(release.connection, release.capability);
		}
		self.changed();
	}
	/// Perform everything one room verb asked for. Notices go before
	/// capabilities are given back: a member asked to leave hears the room's
	/// word on the inbox that goes back a moment later.
	pub fn apply_rooms(&self, effects: rooms::Effects<u64, Ref>) {
		for batch in rooms::wire::batches(&effects.tells) {
			let mut recipients = batch.iter();
			let Some((first, mut encoder)) =
				recipients.find_map(|tell| self.minter(tell.connection).map(|e| (tell, e)))
			else {
				continue;
			};
			let verb = rooms::wire::verb(&first.notice);
			match rooms::wire::arguments(&first.notice, &mut encoder) {
				Ok(args) => {
					self.tell_on(encoder.session, &first.inbox, verb, &args);
					for tell in recipients {
						self.tell(tell.connection, &tell.inbox, verb, &args);
					}
				}
				Err(cause) => self.report(Notice::Undelivered { verb, cause }),
			}
		}
		drop(effects.tells);
		self.announce(&effects.events);
		for release in effects.releases {
			self.give_back(release.connection, release.capability);
		}
		for connection in effects.presence {
			self.state_presence(connection);
		}
		// A verb that only said something left every operator list as it was.
		if effects.inventory_changed {
			self.changed();
		}
	}
	/// State this connection's room presence on the live trace, or withdraw
	/// the claim when it holds none. A claim, not identity: a viewer only
	/// displays it, and stating it here means a member joining, changing
	/// rooms, or leaving is one visible change in the picture rather than a
	/// name frozen at whatever was said first.
	pub(super) fn state_presence(&self, connection: u64) {
		let Some(held) = self.connections.get(&connection) else {
			return;
		};
		let nick = self.rooms.shown_as(connection).map(String::from).or_else(|| {
			self.irc
				.core
				.borrow()
				.bridges()
				.filter(|(_, bridge)| !bridge.pending)
				.find_map(|(_, bridge)| bridge.room.member_nick(connection).map(String::from))
		});
		if *held.presence.borrow() == nick {
			return;
		}
		glowcap::annotate_session(&held.session, nick.as_deref());
		*held.presence.borrow_mut() = nick;
	}
	/// Every watcher hears each directory event in its own shape.
	pub(super) fn announce(&self, events: &[rooms_application::directory::Event]) {
		for event in events {
			let (mut baseline, mut publication) = (None, None);
			for (connection, observer, shape) in self.policy.watchers() {
				let args = match shape {
					Shape::Baseline => &mut baseline,
					Shape::Publication => &mut publication,
				}
				.get_or_insert_with(|| wire::event::<Arguments>(event, shape));
				self.tell(connection, observer, NOTIFY, args);
			}
		}
	}
	pub fn tell_member(&self, tell: &Tell<u64, Ref>) {
		self.tell(tell.connection, &tell.inbox, NOTIFY, &notice_args(&tell.notice));
	}
	/// An exchange let go: the originator hears why when there is a why, and
	/// its reply capability goes back either way. The operator lists it no
	/// longer.
	pub fn reject(&self, dropped: Dropped<u64, Ref>) {
		if let Some(reason) = &dropped.reason {
			self.tell(
				dropped.originator,
				&dropped.reply,
				rooms_application::protocol_data::SIG_REJECT,
				&[Argument::String(reason.clone())],
			);
		}
		self.give_back(dropped.originator, dropped.reply);
		self.changed();
	}
	/// Queue one notification on the session `connection` is served over. A
	/// connection that has gone hears nothing and nobody is told: retirement
	/// owns its cleanup. A refusal from a session still open is reported.
	pub fn tell(&self, connection: u64, target: &Ref, verb: &'static str, args: &[Argument]) -> bool {
		let Some(held) = self.connections.get(&connection) else {
			return false;
		};
		self.tell_on(&held.session, target, verb, args)
	}
	fn tell_on(&self, session: &Session, target: &Ref, verb: &'static str, args: &[Argument]) -> bool {
		match session.tell(target, verb, args) {
			Ok(()) => true,
			Err(cause) => {
				if session.is_open() {
					self.report(Notice::Undelivered { verb, cause });
				}
				false
			}
		}
	}
	/// Return a capability to the session that imported it. A session that
	/// has closed already let its imports go. Dropping the handle then parks
	/// the release for the Host's own cleanup.
	pub fn give_back(&self, connection: u64, capability: Ref) {
		match self.connections.get(&connection) {
			Some(held) if held.session.is_open() => {
				if let Err(cause) = held.session.release(&capability) {
					self.report(Notice::ReleaseFailed(cause));
				}
			}
			_ => drop(capability),
		}
	}
}

/// Direct-opening notices also carry the original opening identity.
pub(super) fn notice_args(notice: &MemberNotice) -> Vec<Argument> {
	let (kind, nick, id) = match notice {
		MemberNotice::Registered { nick, id } => (rooms_application::protocol_data::REGISTERED, nick, id),
		MemberNotice::MintInboxFor { nick, id, .. } => (rooms_application::protocol_data::MINT_INBOX_FOR, nick, id),
		MemberNotice::DirectRequested { nick, id } => (rooms_application::protocol_data::DIRECT_REQUESTED, nick, id),
	};
	let mut args = vec![kind.into(), nick.as_str().into(), id.as_str().into()];
	if let MemberNotice::MintInboxFor { opening, .. } = notice {
		args.push(opening.as_str().into());
	}
	args
}
