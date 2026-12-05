//! A process hosts a terminal in its session. A reader on another host
//! follows it through a share's link and calls its control, and the
//! process's own access decides whether either goes on.
use super::*;
use rooms_application::{
	failure::{Failure, FailureCode},
	live::{
		Control, Controls, Depth, Detail, Held, Share,
		followed::{Reading, Took},
		hosting::{Call, MAX_CALL_BYTES, MAX_CONNECTION_FOLLOWS, MAX_PROCESSES, MAX_SHARE_FOLLOWS, Refusal},
		kind::Kind,
		terminal::{self, Change, Size, Terminal},
	},
	word::Word,
};
use rooms_glowcap::{
	client::workspace::{Hosting, Workspace},
	live::{self as wire, FromProcess, FromReader},
};
use std::cell::{Cell, RefCell};

/// One session on its own host, with a store under the production limits.
pub(super) struct Stage {
	database: Database,
	store: loam::Store,
	attachment: loam::Attachment,
	pub(super) host: Host,
	pub(super) locator: glowcap::Locator,
	pub(super) platform: Platform,
	pub(super) owner: managed::Session<Platform>,
	pub(super) policy: loam::Policy,
	roots: (Ref, Ref),
}
impl Stage {
	/// What an access may do to itself.
	pub(super) fn powers() -> ControlPowers {
		ControlPowers {
			pause: true,
			resume: true,
			revoke: true,
			..Default::default()
		}
	}
	pub(super) async fn open(name: &str, seed: u8, address: &str) -> Self {
		let database = Database::new(name);
		let schemas = managed::schemas();
		let limits = managed::production_limits().unwrap();
		let store = database.open(true, &schemas, limits).await;
		let policy = rooms_glowcap::policy::descriptor().unwrap();
		let payload = managed::initial_payload(session::workspace::Connection::Relay).unwrap();
		let resource = environment::create(&store, &policy, schemas[0], &payload, 3).await;
		let host = Host::from_seed([seed; 32]).unwrap();
		let locator = glowcap::Locator::bare("tcp", address);
		host.set_advertised_locator(&locator).unwrap();
		let platform = Platform::default();
		let reply = std::num::NonZeroUsize::new(8192).unwrap();
		let owner = managed::Session::new(host.clone(), platform.clone(), reply);
		let attachment = store.attach(&host, vec![owner.registration()]).unwrap();
		environment::start_live(&attachment, None, 32).await;
		let roots = environment::restore(&attachment, resource).await;
		owner.bind(roots.0.clone(), roots.1.clone()).unwrap();
		owner.initialize().await.unwrap();
		Self {
			database,
			store,
			attachment,
			host,
			locator,
			platform,
			owner,
			policy,
			roots,
		}
	}
	/// Terms for an access with every permission a session supports.
	pub(super) fn terms(&self) -> loam::PolicyValue {
		let supported: Vec<_> = session::SUPPORTED.iter().map(|permission| permission.key()).collect();
		self.policy.value_for_kind(session::KIND, &supported, &[]).unwrap()
	}
	/// A link to what the session published under `name`.
	pub(super) fn link(&self, name: &str) -> String {
		glowcap::format_sturdyref(&self.locator, name.as_bytes(), glowcap::CaptpVersion::V1_0).unwrap()
	}
	pub(super) async fn close(mut self) {
		drop((self.roots, self.owner));
		self.attachment.close().await.unwrap();
		self.host.close(PendingWork::Cancel).await.unwrap();
		environment::close(&mut self.store).await;
		self.database.remove();
	}
}

/// A reader with no session behind it: its copy, and the line its host
/// ended the follow with.
pub(super) struct Raw {
	reading: Reading<Ref>,
	ended: Option<String>,
}
pub(super) type Read = Rc<RefCell<Raw>>;
pub(super) fn revision(read: &Read) -> Option<u64> {
	read.borrow().reading.copy().revision()
}
/// Whether the host ended the follow as one whose link now names nothing.
fn gone(read: &Read) -> bool {
	let read = read.borrow();
	let said = read.ended.as_deref().and_then(Failure::parse);
	said.is_some_and(|failure| failure.code == FailureCode::LiveObjectGone)
}
fn written(read: &Read) -> usize {
	let state = read.borrow().reading.copy().state();
	let held = state.map(|state| serde_json::from_slice::<Terminal>(&state).unwrap());
	held.map_or(0, |held| held.bytes().len())
}
/// Where a reader's sends go, on the reader's own host.
fn inbox(reader: &Host) -> (Ref, Read) {
	let (inbox, read, _) = counting_inbox(reader);
	(inbox, read)
}
/// An inbox, and how many messages it has taken.
pub(super) fn counting_inbox(reader: &Host) -> (Ref, Read, Rc<Cell<usize>>) {
	let read = Rc::new(RefCell::new(Raw {
		reading: Reading::new(&Kind::of::<Terminal>()),
		ended: None,
	}));
	let (reading, took) = (read.clone(), Rc::new(Cell::new(0)));
	let taking = took.clone();
	let inbox = reader.spawn(move |verb, args| {
		taking.set(taking.get() + 1);
		let mut raw = reading.borrow_mut();
		if let Took::Ended(why) = raw.reading.take(wire::told(verb, args))? {
			raw.ended = Some(why.into());
		}
		Ok(Argument::Void)
	});
	(inbox.unwrap(), read, took)
}
pub(super) async fn until(mut met: impl FnMut() -> bool) {
	while !met() {
		environment::yield_turn().await;
	}
}
/// What `asked` is answered within a bounded number of turns, as a request
/// the session refuses in its own turn is while it applies nothing.
pub(super) async fn answered<T>(asked: impl IntoFuture<Output = T>) -> T {
	let mut asked = std::pin::pin!(asked.into_future());
	let answer = within_turns(&mut asked).await;
	answer.expect("a request waited for a session that applies nothing")
}
/// What `asked` is answered within as many turns as `answered` waits, or
/// nothing while it still waits.
pub(super) async fn within_turns<F: Future + Unpin>(asked: &mut F) -> Option<F::Output> {
	for _ in 0..200 {
		tokio::select! { biased;
			answer = &mut *asked => return Some(answer),
			() = environment::yield_turn() => {}
		}
	}
	None
}
pub(super) async fn follow(reader: &Host, link: &Ref, depth: Depth, inbox: &Ref) -> Result<Argument> {
	let (verb, args) = FromReader::Follow { depth, inbox }.write();
	reader.send(link, verb, &args).await
}
/// Call the terminal's control, and have its process answer the call it
/// is sent with `outcome`.
async fn stop(
	reader: &Host,
	control: &Ref,
	hosting: &Hosting<Platform>,
	calls: &RefCell<Vec<Call>>,
	outcome: std::result::Result<&[u8], &str>,
) -> (Call, Result<Argument>) {
	let verb = Word::new("stop").unwrap();
	let (said, args) = FromReader::Call { verb, body: b"now" }.write();
	let answering = async {
		until(|| !calls.borrow().is_empty()).await;
		let call = calls.borrow_mut().remove(0);
		hosting.settle(call.id, outcome).await.unwrap();
		call
	};
	let (answer, call) = tokio::join!(reader.send(control, said, &args), answering);
	(call, answer)
}

#[cfg(all(test, not(target_arch = "wasm32")))]
#[tokio::test]
async fn a_process_hosts_a_terminal_a_reader_on_another_host_follows_and_operates() {
	run().await;
}
pub(super) async fn run() {
	tokio::task::LocalSet::new()
		.run_until(async {
			environment::within(20_000, async {
				let stage = Stage::open("live-hosting", 141, "127.0.0.1:9011").await;
				let (host, platform, locator) = (stage.host.clone(), stage.platform.clone(), stage.locator.clone());
				let (owner, policy) = (&stage.owner, &stage.policy);
				let (terms, powers) = (stage.terms(), Stage::powers());
				let reader = Host::from_seed([142; 32]).unwrap();
				let (source, control) = owner.derive(terms, 1, powers).await.unwrap();
				let (sibling, _sibling_control) = owner.derive(terms, 0, powers).await.unwrap();
				let (third, _third_control) = owner.derive(terms, 0, powers).await.unwrap();
				let observing = [rooms_application::content::permissions::Permission::ObserveWorkspace.key()];
				let observing = policy.value_for_kind(session::KIND, &observing, &[]).unwrap();
				let (observer, _) = owner.derive(observing, 0, ControlPowers::default()).await.unwrap();

				// The process: an inbox its calls come to, and its hosting.
				let calls = Rc::new(RefCell::new(Vec::new()));
				let taken = calls.clone();
				let process = host
					.spawn(move |verb, args| {
						assert_eq!(verb, Some(wire::CALL));
						taken.borrow_mut().push(wire::read_call(args)?);
						Ok(Argument::Void)
					})
					.unwrap();
				let workspace = Workspace::local(host.clone(), platform.clone(), source.clone());
				// Asking to host twice before the session has applied either is
				// one hosting, so what one opens the other changes.
				let (hosting, again) = tokio::join!(workspace.live_hosting(&process), workspace.live_hosting(&process));
				let (hosting, again) = (hosting.unwrap(), again.unwrap());
				let watching = Workspace::local(host.clone(), platform.clone(), observer.clone());
				assert!(
					watching.live_hosting(&process).await.is_err(),
					"an access that may only read hosts nothing"
				);
				let operate = Word::new("operate").unwrap();
				let held = Held(4);
				let operated = Control {
					word: operate.clone(),
					reference: held,
				};
				let opened = Terminal::new("tests".into(), "cargo test".into(), Size::DEFAULT, Some(operated)).unwrap();
				let object = hosting.open(&opened, None).await.unwrap();
				let line = vec![b'x'; terminal::MAX_WRITE_BYTES];
				for _ in 0..5 {
					again
						.change::<Terminal>(object, &Change::Write(line.clone()))
						.await
						.unwrap();
				}
				let tall = Size {
					columns: 80,
					rows: 2400,
				};
				let refused = hosting
					.change::<Terminal>(object, &Change::Resize(tall))
					.await
					.unwrap_err();
				assert!(
					refused.to_string().contains(&terminal::Refusal::Size.to_string()),
					"{refused}"
				);
				let shown = Share {
					detail: Detail::Full,
					controls: Controls::new([operate.clone()]).unwrap(),
				};
				let (share, name) = hosting.share(object, shown, None).await.unwrap();

				// The reader, on its own host, reaches the object by its link.
				let uri = stage.link(&name);
				let (dialed, accepted) = results::connect(&reader, &host, &locator, gate::Gate::default()).await;
				let link = reader.enliven(&uri).await.unwrap();
				let (to, read) = inbox(&reader);
				let kind = follow(&reader, &link, Depth::Whole, &to).await.unwrap();
				assert_eq!(kind.as_str(), Some(terminal::KIND));
				until(|| revision(&read) == Some(5)).await;
				assert_eq!(
					written(&read),
					5 * terminal::MAX_WRITE_BYTES,
					"a first send of more than one page arrives whole"
				);
				hosting
					.change::<Terminal>(object, &Change::Write(b"ok\n".to_vec()))
					.await
					.unwrap();
				until(|| revision(&read) == Some(6)).await;
				assert_eq!(written(&read), 5 * terminal::MAX_WRITE_BYTES + 3);

				// The control that came beside the snapshot reaches the process,
				// and the reader hears exactly what the process answers.
				let operator = read.borrow().reading.control_reference(held).cloned();
				let operator = &operator.expect("a share that operates carries the terminal's one control");
				let (call, answer) = stop(&reader, operator, &hosting, &calls, Ok(b"stopped")).await;
				assert_eq!(
					(
						call.share,
						call.object,
						call.control,
						call.verb.as_str(),
						&call.body[..]
					),
					(share, object, held, "stop", &b"now"[..])
				);
				assert_eq!(answer.unwrap(), Argument::Bytes(b"stopped".to_vec()));
				let (_, answer) = stop(&reader, operator, &hosting, &calls, Err("not while it runs")).await;
				let refused = answer.unwrap_err();
				assert!(refused.to_string().contains("not while it runs"), "{refused}");
				let verb = Word::new("stop").unwrap();
				let long = vec![0; MAX_CALL_BYTES + 1];
				let (said, args) = FromReader::Call {
					verb: verb.clone(),
					body: &long,
				}
				.write();
				let refused = reader.send(operator, said, &args).await.unwrap_err();
				assert!(refused.to_string().contains(&Refusal::Size.to_string()), "{refused}");
				let (said, args) = FromReader::Call { verb, body: b"now" }.write();
				assert!(
					reader.send(&link, said, &args).await.is_err(),
					"a link is the object and not its control"
				);

				// A second reader follows, and leaves when it asks to.
				let (brief, briefly) = inbox(&reader);
				follow(&reader, &link, Depth::Brief, &brief).await.unwrap();
				until(|| revision(&briefly) == Some(6)).await;
				let (leave, leaving) = FromReader::Unfollow { inbox: &brief }.write();
				assert_eq!(
					reader.send(&link, leave, &leaving).await.unwrap(),
					Argument::Boolean(true)
				);
				assert_eq!(
					reader.send(&link, leave, &leaving).await.unwrap(),
					Argument::Boolean(false)
				);

				// A call its process holds is refused when the access pauses,
				// with no reader arriving.
				let pausing = async {
					until(|| !calls.borrow().is_empty()).await;
					publication_results::lifecycle(&host, &control, "pause").await;
				};
				let (held_back, ()) = tokio::join!(reader.send(operator, said, &args), pausing);
				let refused = held_back.unwrap_err();
				assert!(refused.to_string().contains(&Refusal::Paused.to_string()), "{refused}");
				calls.borrow_mut().clear();
				// A paused access hosts nothing more and its shares are refused.
				// The reader that follows stays, and is owed what comes after.
				let more = Change::Write(b"more\n".to_vec());
				assert!(hosting.change::<Terminal>(object, &more).await.is_err());
				let refused = reader.send(operator, said, &args).await.unwrap_err();
				assert!(refused.to_string().contains(&Refusal::Paused.to_string()), "{refused}");
				assert!(follow(&reader, &link, Depth::Brief, &brief).await.is_err());
				assert!(calls.borrow().is_empty() && read.borrow().ended.is_none());
				publication_results::lifecycle(&host, &control, "resume").await;
				hosting.change::<Terminal>(object, &more).await.unwrap();
				until(|| revision(&read) == Some(7)).await;
				let (_, answer) = stop(&reader, operator, &hosting, &calls, Ok(b"")).await;
				assert_eq!(answer.unwrap(), Argument::Bytes(Vec::new()));

				// A revoked access loses everything it hosted when it is revoked,
				// and its follower is told with no reader arriving.
				publication_results::lifecycle(&host, &control, "revoke").await;
				until(|| gone(&read)).await;
				assert!(reader.send(operator, said, &args).await.is_err());
				assert!(follow(&reader, &link, Depth::Whole, &to).await.is_err());
				assert!(hosting.withdraw(object).await.is_err());

				// Another access hosts on, and the session's close ends it.
				let other = host.spawn(|_, _| Ok(Argument::Void)).unwrap();
				let lasting = Workspace::local(host.clone(), platform.clone(), sibling.clone())
					.live_hosting(&other)
					.await
					.unwrap();
				let kept = lasting.open(&opened, None).await.unwrap();
				let watched = Share {
					detail: Detail::Outline,
					controls: Controls::new([]).unwrap(),
				};
				let (first, name) = lasting.share(kept, watched.clone(), None).await.unwrap();
				let (second, _) = lasting.share(kept, watched.clone(), None).await.unwrap();
				lasting.unshare(second).await.unwrap();
				assert!(lasting.unshare(second).await.is_err() && first != second);
				let uri = stage.link(&name);
				let (last, lastly) = inbox(&reader);
				let kept_link = reader.enliven(&uri).await.unwrap();
				follow(&reader, &kept_link, Depth::Brief, &last).await.unwrap();
				until(|| revision(&lastly) == Some(0)).await;
				assert!(
					lastly.borrow().reading.control_reference(held).is_none(),
					"a share that only watches is sent no control"
				);

				// A reader that never takes a send is let go once a request's
				// bound passes, and told why.
				let parked = Rc::new(RefCell::new(Vec::new()));
				let told = Rc::new(RefCell::new(None::<String>));
				let slow = {
					let (host, parked, told) = (reader.clone(), parked.clone(), told.clone());
					reader
						.spawn(move |verb, args| {
							if verb == Some(wire::ENDED) {
								if let Some(Argument::String(line)) = args.first() {
									*told.borrow_mut() = Some(line.clone());
								}
							} else if let Some(answer) = host.defer_turn_if_answer().unwrap() {
								parked.borrow_mut().push(answer);
							}
							Ok(Argument::Void)
						})
						.unwrap()
				};
				follow(&reader, &kept_link, Depth::Brief, &slow).await.unwrap();
				until(|| !parked.borrow().is_empty()).await;
				platform.only.set(Some("live::job::Taken"));
				platform.expired.set(true);
				until(|| told.borrow().is_some()).await;
				platform.expired.set(false);
				platform.only.set(None);
				let line = told.borrow().clone().unwrap();
				assert!(line.contains(&Refusal::Slow.to_string()), "{line}");
				drop((parked, slow));

				// One share holds a bounded part of the follows a session
				// admits, and the reader holds one of them.
				let crowd = Host::from_seed([143; 32]).unwrap();
				let (came, met) = results::connect(&crowd, &host, &locator, gate::Gate::default()).await;
				let crowded = crowd.enliven(&uri).await.unwrap();
				let took = Rc::new(Cell::new(0));
				let taking = took.clone();
				let many = crowd.spawn(move |_, _| {
					taking.set(taking.get() + 1);
					Ok(Argument::Void)
				});
				let many = many.unwrap();
				for _ in 0..MAX_CONNECTION_FOLLOWS {
					follow(&crowd, &crowded, Depth::Brief, &many).await.unwrap();
				}
				// One connection holds a bounded part of a share.
				let bounded = follow(&crowd, &crowded, Depth::Brief, &many).await.unwrap_err();
				assert!(bounded.to_string().contains(&Refusal::Full.to_string()), "{bounded}");
				// Another connection follows the rest of the share, and no
				// more, and another share of the object is followed on.
				let throng = Host::from_seed([144; 32]).unwrap();
				let (gathered, joined) = results::connect(&throng, &host, &locator, gate::Gate::default()).await;
				let late_link = throng.enliven(&uri).await.unwrap();
				let spare = throng.spawn(|_, _| Ok(Argument::Void)).unwrap();
				for _ in 0..MAX_SHARE_FOLLOWS - 1 - MAX_CONNECTION_FOLLOWS {
					follow(&throng, &late_link, Depth::Brief, &spare).await.unwrap();
				}
				let thronged = follow(&throng, &late_link, Depth::Brief, &spare).await.unwrap_err();
				assert!(thronged.to_string().contains(&Refusal::Full.to_string()), "{thronged}");
				let (_, aside) = lasting.share(kept, watched.clone(), None).await.unwrap();
				let aside = stage.link(&aside);
				let aside = reader.enliven(&aside).await.unwrap();
				let sink = reader.spawn(|_, _| Ok(Argument::Void)).unwrap();
				follow(&reader, &aside, Depth::Brief, &sink).await.unwrap();
				// The crowd takes every send, and is answered once more after
				// them, before its connection ends.
				until(|| took.get() == MAX_CONNECTION_FOLLOWS).await;
				let apart = crowd.spawn(|_, _| Ok(Argument::Void)).unwrap();
				let (leave, leaving) = FromReader::Unfollow { inbox: &apart }.write();
				assert_eq!(
					crowd.send(&crowded, leave, &leaving).await.unwrap(),
					Argument::Boolean(false)
				);
				drop((crowded, many, apart));
				came.close(PendingWork::Cancel).await.unwrap();
				met.close(PendingWork::Cancel).await.unwrap();
				crowd.close(PendingWork::Cancel).await.unwrap();
				// A reader whose connection ended holds no place among the
				// followers, so the share it filled is followed again.
				while let Err(full) = follow(&throng, &late_link, Depth::Brief, &spare).await {
					assert!(full.to_string().contains(&Refusal::Full.to_string()), "{full}");
					environment::yield_turn().await;
				}

				// What a process is answered reaches what it opened and nothing
				// another did.
				let unearned = host.spawn(|_, _| Ok(Argument::Void)).unwrap();
				let beside = Workspace::local(host.clone(), platform.clone(), third.clone())
					.live_hosting(&unearned)
					.await
					.unwrap();
				let reached = beside.withdraw(kept).await.unwrap_err();
				assert!(reached.to_string().contains(&Refusal::Object.to_string()), "{reached}");
				assert!(lastly.borrow().ended.is_none());

				// An access that asks to host and never attaches keeps its place
				// only until another access needs one. As many ask as there are
				// places, so the first of them has given its place up.
				let mut waiting = Vec::new();
				for _ in 0..MAX_PROCESSES {
					let (access, _) = owner.derive(terms, 0, powers).await.unwrap();
					let desk = host.send(&access, wire::HOSTING, &[]).await.unwrap();
					waiting.push((access, Ref::try_from(&desk).unwrap()));
				}
				let (late, _) = owner.derive(terms, 0, powers).await.unwrap();
				let latest = Workspace::local(host.clone(), platform.clone(), late.clone());
				let latest = latest.live_hosting(&unearned).await.unwrap();
				latest.open(&opened, None).await.unwrap();
				let (first, desk) = waiting.remove(0);
				let (attach, inbox) = FromProcess::Attach { inbox: &unearned }.write();
				let given_up = host.send(&desk, attach, &inbox).await.unwrap_err();
				assert!(
					given_up.to_string().contains(&Refusal::Process.to_string()),
					"{given_up}"
				);
				// Its desk is refused in its own turn and queues nothing, so it
				// is answered while the session applies nothing.
				platform.suspended.set(true);
				for _ in 0..3 {
					let refused = answered(host.send(&desk, attach, &inbox)).await.unwrap_err();
					assert!(refused.to_string().contains(&Refusal::Process.to_string()), "{refused}");
				}
				platform.suspended.set(false);
				let returned = Workspace::local(host.clone(), platform.clone(), first.clone());
				let returned = returned.live_hosting(&unearned).await.unwrap();
				returned.open(&opened, None).await.unwrap();

				owner.close().await.unwrap();
				until(|| gone(&lastly)).await;
				assert!(lasting.withdraw(kept).await.is_err());
				let stopped = follow(&reader, &kept_link, Depth::Brief, &sink).await.unwrap_err();
				assert!(stopped.to_string().contains(&Refusal::Closed.to_string()), "{stopped}");

				drop((hosting, again, lasting, beside, workspace, watching));
				drop((waiting, late, latest, first, desk, returned, aside));
				drop((
					link, kept_link, late_link, to, brief, spare, sink, last, process, other, unearned,
				));
				drop((source, control, sibling, third, observer));
				dialed.close(PendingWork::Cancel).await.unwrap();
				accepted.close(PendingWork::Cancel).await.unwrap();
				gathered.close(PendingWork::Cancel).await.unwrap();
				joined.close(PendingWork::Cancel).await.unwrap();
				throng.close(PendingWork::Cancel).await.unwrap();
				reader.close(PendingWork::Cancel).await.unwrap();
				stage.close().await;
			})
			.await
			.expect("live hosting proof deadline");
		})
		.await;
}
