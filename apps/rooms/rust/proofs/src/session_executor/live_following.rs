//! A session follows the live objects its views show. A view asks its
//! session for a hold on the object a line links and reads through it, and
//! the session keeps the hold while it is read. Each object is a copy the
//! session holds apart from the conversation's lines while a view wants it,
//! and what its host says and sends decides how the follow stops.
use super::{
	live_hosting::{Stage, counting_inbox, follow as ask, revision, until},
	*,
};
use rooms_application::{
	live::{
		Controls, Depth, Detail, Share,
		following::{self, Refusal, Stopped, Wanted},
		source::{MAX_FOLLOWERS, MAX_IN_FLIGHT},
		terminal::{self, Size, Terminal},
		transcript::{self, Change, Ending, Head, Progress, Transcript},
	},
	room::authority::REQUEST_TIMEOUT_MS,
};
use rooms_glowcap::client::{
	Tasks,
	workspace::{Follow, Workspace},
};
use std::cell::{Cell, RefCell};
use tokio::sync::{oneshot, watch};

/// A turn as a line shows it.
fn turn(link: &str) -> Wanted {
	Wanted::new(transcript::KIND, link, "brief").unwrap()
}
/// A command with what it wrote, as its opened view shows it.
pub(super) fn command(link: &str) -> Wanted {
	Wanted::new(terminal::KIND, link, "whole").unwrap()
}
/// Read a hold until it reads what `met` accepts.
pub(super) async fn reads(hold: &Follow<Platform>, met: impl Fn(&following::View) -> bool) -> following::View {
	loop {
		if let Some(read) = hold.read().await.unwrap()
			&& met(&read)
		{
			return read;
		}
	}
}
/// Read an object that does not change. The scenario's clock passes a
/// second at a time, once `meanwhile` is done, until the read answers.
async fn quiet(
	hold: &Follow<Platform>,
	clock: &watch::Sender<u64>,
	meanwhile: impl Future<Output = ()>,
) -> Option<following::View> {
	let answered = Cell::new(false);
	let waits = async {
		let read = hold.read().await;
		answered.set(true);
		read
	};
	let passes = async {
		meanwhile.await;
		while !answered.get() {
			clock.send_modify(|now| *now += 1_000);
			environment::yield_turn().await;
		}
	};
	let (read, ()) = tokio::join!(waits, passes);
	read.unwrap()
}
/// What a view has read through its hold.
#[derive(Clone, Default)]
struct Read {
	last: Option<following::View>,
	ended: Option<Ended>,
}
/// How a view stopped reading.
#[derive(Clone, Debug, PartialEq)]
enum Ended {
	/// The session refused it a read, in these words.
	Refused(String),
	Left,
}
/// A view as a page keeps one. It shows what it read last, and reads its
/// hold again as soon as each read is answered, so the hold lasts.
struct Showing {
	read: watch::Receiver<Read>,
	leave: oneshot::Sender<()>,
	_reading: <Platform as Tasks>::Task,
}
impl Showing {
	async fn of(page: &Workspace<Platform>, wanted: Wanted) -> Self {
		let hold = page.live_following(&wanted).await.unwrap();
		let (seen, read) = watch::channel(Read::default());
		let (leave, mut left) = oneshot::channel();
		let reading = Platform::default().spawn(async move {
			loop {
				let next = tokio::select! {
					biased;
					_ = &mut left => break,
					next = hold.read() => next,
				};
				match next {
					Ok(None) => {}
					Ok(Some(view)) => seen.send_modify(|read| read.last = Some(view)),
					Err(error) => {
						let refused = Ended::Refused(error.to_string());
						return seen.send_modify(|read| read.ended = Some(refused));
					}
				}
			}
			hold.release().await.unwrap();
			seen.send_modify(|read| read.ended = Some(Ended::Left));
		});
		Self {
			read,
			leave,
			_reading: reading,
		}
	}
	/// Wait for the view to read what `met` accepts.
	async fn shows(&mut self, met: impl Fn(&following::View) -> bool) -> following::View {
		let accepted = |read: &Read| read.ended.is_some() || read.last.as_ref().is_some_and(&met);
		let read = self.read.wait_for(accepted).await.unwrap().clone();
		assert_eq!(read.ended, None, "a view stopped reading before it read this");
		read.last.unwrap()
	}
	async fn stops(&mut self, why: Stopped) -> following::View {
		self.shows(|read| read.stopped.is_some_and(|stopped| stopped == why))
			.await
	}
	/// Wait for the session to refuse the view a read.
	async fn refused(&mut self) {
		let refused = |read: &Read| matches!(read.ended, Some(Ended::Refused(_)));
		self.read.wait_for(refused).await.unwrap();
	}
	/// Let the hold go, as a view does when its line is hidden.
	async fn leave(mut self) {
		self.leave.send(()).unwrap();
		let left = |read: &Read| read.ended == Some(Ended::Left);
		self.read.wait_for(left).await.unwrap();
	}
}
/// The revision of the copy a view read.
pub(super) fn at(read: &following::View) -> Option<u64> {
	read.copy.as_ref().map(|copy| copy.revision)
}
fn title(read: &following::View) -> String {
	let copy = read.copy.as_ref().expect("a copy");
	serde_json::from_slice::<Transcript>(&copy.state)
		.unwrap()
		.head()
		.title
		.clone()
}

#[tokio::test]
async fn a_session_follows_what_its_views_show_and_stops_by_what_each_host_says() {
	run().await;
}
pub(super) async fn run() {
	tokio::task::LocalSet::new()
		.run_until(async {
			environment::within(20_000, async {
				let hosting = Stage::open("live-following-host", 151, "127.0.0.1:9011").await;
				let reading = Stage::open("live-following-reader", 152, "127.0.0.1:9012").await;
				let trouble = Rc::new(RefCell::new(Vec::new()));
				let told = trouble.clone();
				let report = move |scope: &str, _: &_| told.borrow_mut().push(scope.to_owned());
				reading.owner.on_trouble(report).unwrap();
				let (host, reader) = (&hosting.host, &reading.owner);

				// A process hosts a turn and a command, and shares each.
				let terms = hosting.terms();
				let (source, control) = hosting.owner.derive(terms, 1, Stage::powers()).await.unwrap();
				let process = host.spawn(|_, _| Ok(Argument::Void)).unwrap();
				let desk = Workspace::local(host.clone(), hosting.platform.clone(), source.clone());
				let desk = desk.live_hosting(&process).await.unwrap();
				let head = Head {
					title: "fix the flaky test".into(),
					producer: "builder".into(),
					progress: Progress::Working,
					stop: None,
					within: None,
					room_askers: Vec::new(),
				};
				let opened = desk.open(&Transcript::new(head).unwrap(), None).await.unwrap();
				let ran = Terminal::new("tests".into(), "cargo test".into(), Size::DEFAULT, None).unwrap();
				let ran = desk.open(&ran, None).await.unwrap();
				let shown = || Share {
					detail: Detail::Full,
					controls: Controls::new([]).unwrap(),
				};
				let (_, turn_name) = desk.share(opened, shown(), None).await.unwrap();
				let (_, command_name) = desk.share(ran, shown(), None).await.unwrap();
				let (aside, aside_name) = desk.share(ran, shown(), None).await.unwrap();
				let (_, later_name) = desk.share(ran, shown(), None).await.unwrap();
				let turn_link = hosting.link(&turn_name);
				let command_link = hosting.link(&command_name);
				let (dialed, accepted) =
					results::connect(&reading.host, host, &hosting.locator, gate::Gate::default()).await;

				// A page reaches its session through an access that may observe.
				let (seen, access) = reader.derive(reading.terms(), 1, Stage::powers()).await.unwrap();
				let page = Workspace::local(reading.host.clone(), Platform::default(), seen.clone());

				// A view asks its session for the turn and reads it through the
				// hold it is answered. Its session follows, and a read answers
				// once the object has changed. The session's waits run on this
				// scenario's clock while one view holds one object.
				let clock = watch::Sender::new(0_u64);
				*reading.platform.clock_ms.borrow_mut() = Some(clock.clone());
				let hold = page.live_following(&turn(&turn_link)).await.unwrap();
				reads(&hold, |read| at(read) == Some(0)).await;
				// A view reads once at a time. A read that waits while nothing
				// changes answers nothing new, well before a hold could lapse.
				let twice = async {
					let twice = hold.read().await.err().unwrap();
					assert!(twice.to_string().contains("once at a time"), "{twice}");
				};
				assert_eq!(quiet(&hold, &clock, twice).await, None);
				// A hold lasts while it is read, for each read gives it a
				// request's time again. Asked nothing for that long, it is let
				// go.
				let nearly = REQUEST_TIMEOUT_MS - 1_000;
				clock.send_modify(|now| *now += nearly);
				environment::yield_turn().await;
				let retitle = Change::Title("fix it twice".into());
				desk.change::<Transcript>(opened, &retitle).await.unwrap();
				let read = reads(&hold, |read| at(read) == Some(1)).await;
				assert_eq!(title(&read), "fix it twice");
				clock.send_modify(|now| *now += nearly);
				environment::yield_turn().await;
				assert_eq!(quiet(&hold, &clock, async {}).await, None);
				clock.send_modify(|now| *now += REQUEST_TIMEOUT_MS);
				environment::yield_turn().await;
				let lapsed = hold.read().await.err().unwrap();
				assert!(lapsed.to_string().contains(&Refusal::Follow.to_string()), "{lapsed}");
				drop(hold);

				let back = page.live_following(&turn(&turn_link)).await.unwrap();
				let same = reads(&back, |read| read.copy.is_some()).await;
				assert_eq!(same.copy, read.copy);
				assert_ne!(same.current, read.current);
				assert_ne!(same.children, read.children);
				back.release().await.unwrap();

				// The reader went away before the producer changed the title.
				// Inspect the first copy rather than skipping stale revisions.
				let rename = async |title: &str| {
					desk.change::<Transcript>(opened, &Change::Title(title.into()))
						.await
						.unwrap();
				};
				rename("while away").await;
				let hold = page.live_following(&turn(&turn_link)).await.unwrap();
				let fresh = reads(&hold, |read| read.copy.is_some()).await;
				assert_eq!((at(&fresh), title(&fresh).as_str()), (Some(2), "while away"));
				rename("back at work").await;
				let next = reads(&hold, |_| true).await;
				assert_eq!((at(&next), title(&next).as_str()), (Some(3), "back at work"));
				assert_eq!(quiet(&hold, &clock, async {}).await, None);
				reading.platform.clock_ms.borrow_mut().take();

				// A paused access reads nothing and follows nothing more.
				publication_results::lifecycle(&reading.host, &access, "pause").await;
				let unread = hold.read().await.err().unwrap();
				let unasked = page.live_following(&turn(&turn_link)).await.err().unwrap();
				assert_eq!(unread.to_string(), unasked.to_string(), "{unread}");
				publication_results::lifecycle(&reading.host, &access, "resume").await;
				hold.release().await.unwrap();

				// A view shows the turn as a page does, reading again as soon as
				// each read is answered. A second view of the same object reads
				// the one copy at once.
				let show = |wanted| Showing::of(&page, wanted);
				let mut first = show(turn(&turn_link)).await;
				let shared = first.shows(|read| at(read) == Some(3)).await;
				assert_eq!(shared.copy, next.copy);
				let mut second = show(turn(&turn_link)).await;
				assert_eq!(second.shows(|_| true).await, shared);
				// A session follows nothing of a kind it has no code for, and
				// nothing a line could not link.
				let unknown = Wanted::new("whiteboard", &turn_link, "brief").unwrap();
				let unknown = page.live_following(&unknown).await.err().unwrap();
				assert!(unknown.to_string().contains(&Refusal::Kind.to_string()), "{unknown}");
				assert!(Wanted::new(transcript::KIND, "the turn", "brief").is_err());

				// A follower on another host stops answering. The session's
				// follow of the same object goes on, and the slow one gets a
				// fresh snapshot once its answers arrive.
				let mut running = show(command(&command_link)).await;
				running.shows(|read| at(read) == Some(0)).await;
				let slow = Host::from_seed([153; 32]).unwrap();
				let held = gate::Gate::default();
				let (came, met) = results::connect(&slow, host, &hosting.locator, held.clone()).await;
				let slow_link = slow.enliven(&command_link).await.unwrap();
				let (to, behind, took) = counting_inbox(&slow);
				ask(&slow, &slow_link, Depth::Whole, &to).await.unwrap();
				until(|| revision(&behind) == Some(0)).await;
				let before = took.get();
				held.block();
				let unsettled = u64::from(MAX_IN_FLIGHT);
				let written = 2 * unsettled;
				for _ in 0..written {
					let write = terminal::Change::Write(b"ok\n".to_vec());
					desk.change::<Terminal>(ran, &write).await.unwrap();
				}
				running.shows(|read| at(read) == Some(written)).await;
				until(|| revision(&behind) == Some(unsettled)).await;
				held.open();
				until(|| revision(&behind) == Some(written)).await;
				assert_eq!(
					took.get() - before,
					usize::from(MAX_IN_FLIGHT) + 1,
					"a follower that fell behind is sent one snapshot and no step it missed"
				);

				// A closed object keeps its copy and is followed no more. A view
				// that wants it later reads what the session kept.
				let done = Change::Progress(Progress::Closed(Ending::Done));
				desk.change::<Transcript>(opened, &done).await.unwrap();
				let closed = first.stops(Stopped::Closed).await;
				assert_eq!((at(&closed), title(&closed).as_str()), (Some(4), "back at work"));
				assert_eq!(second.stops(Stopped::Closed).await, closed);
				first.leave().await;
				second.leave().await;
				let mut kept = show(turn(&turn_link)).await;
				let replayed = kept.stops(Stopped::Closed).await;
				assert_eq!(replayed.copy, closed.copy);

				// A withdrawn share and a link that names nothing are gone, with
				// no copy.
				let mut shared = show(command(&hosting.link(&aside_name))).await;
				shared.shows(|read| at(read) == Some(written)).await;
				desk.unshare(aside).await.unwrap();
				let gone = following::View {
					stopped: Some(Stopped::Gone),
					copy: None,
					current: None,
					children: None,
				};
				assert_eq!(shared.stops(Stopped::Gone).await, gone);
				shared.leave().await;
				// No view is listening when a second share is withdrawn. The
				// first answer on reopening must not expose the old copy.
				let (other, name) = desk.share(ran, shown(), None).await.unwrap();
				let wanted = command(&hosting.link(&name));
				let mut away = show(wanted.clone()).await;
				away.shows(|read| at(read) == Some(written)).await;
				away.leave().await;
				desk.unshare(other).await.unwrap();
				// Read every answer directly. A watch channel can coalesce the
				// initial empty view and the result of resolving the link.
				let reopened = page.live_following(&wanted).await.unwrap();
				let terminal = reads(&reopened, |view| {
					assert!(view.copy.is_none() && view.current.is_none() && view.children.is_none());
					view.stopped.is_some()
				})
				.await;
				assert_eq!(terminal, gone);
				reopened.release().await.unwrap();
				let mut unnamed = show(command(&hosting.link("nothing"))).await;
				assert_eq!(unnamed.stops(Stopped::Gone).await, gone);

				// A link whose object is of another kind retires that one copy,
				// and the session records why.
				let mut mistaken = show(turn(&command_link)).await;
				let retired = mistaken.stops(Stopped::Retired).await;
				assert_eq!(retired.copy, None);
				assert_eq!(*trouble.borrow(), ["retire a followed live object's copy"]);

				// A view that goes tells its host, so a line shown and hidden
				// again and again uses up none of the places its host has.
				let later = command(&hosting.link(&later_name));
				for _ in 0..=MAX_FOLLOWERS {
					let passing = page.live_following(&later).await.unwrap();
					let read = reads(&passing, |read| read.stopped.is_some() || read.copy.is_some()).await;
					assert_eq!(read.stopped, None);
					passing.release().await.unwrap();
				}

				// A page can also disappear without sending Release. Losing its
				// last reference must return the reader slot outside the Host callback.
				let vanished = page.live_following(&later).await.unwrap();
				reads(&vanished, |read| read.copy.is_some()).await;
				drop(vanished);
				environment::yield_turn().await;
				assert_eq!(*trouble.borrow(), ["retire a followed live object's copy"]);

				// The process's paused access refuses a new follow. After the
				// resume, the next view to want the object asks again for every
				// view that holds it.
				publication_results::lifecycle(host, &control, "pause").await;
				let mut paused = show(later.clone()).await;
				assert_eq!(paused.stops(Stopped::Paused).await.copy, None);
				publication_results::lifecycle(host, &control, "resume").await;
				let mut resumed = show(later).await;
				let again = resumed.shows(|read| at(read) == Some(written)).await;
				assert_eq!(paused.shows(|read| read.stopped.is_none()).await, again);
				paused.leave().await;

				// A host that answers and refuses is told apart from one that
				// cannot be reached. The command's share has every follower it
				// may have, over as many connections as that takes, so its host
				// refuses the session's next follow of it.
				let throng = Host::from_seed([154; 32]).unwrap();
				let (gathered, joined) = results::connect(&throng, host, &hosting.locator, gate::Gate::default()).await;
				let throng_link = throng.enliven(&command_link).await.unwrap();
				let mut crowd = Vec::new();
				for (from, link) in [(&slow, &slow_link), (&throng, &throng_link)] {
					while crowd.len() <= MAX_FOLLOWERS {
						let (inbox, ..) = counting_inbox(from);
						if ask(from, link, Depth::Whole, &inbox).await.is_err() {
							break;
						}
						crowd.push(inbox);
					}
				}
				assert!(
					crowd.len() < MAX_FOLLOWERS,
					"the command took a follower past its bound"
				);
				let brief = Wanted::new(terminal::KIND, &command_link, "brief").unwrap();
				let mut crowded = show(brief).await;
				assert_eq!(crowded.stops(Stopped::Refused).await.copy, None);
				crowded.leave().await;
				// A link on a transport this session does not dial names a host
				// the session never asked.
				let elsewhere = glowcap::Locator::bare("tcp", "127.0.0.1:9150");
				let elsewhere = glowcap::format_sturdyref(&elsewhere, b"elsewhere", glowcap::CaptpVersion::V1_0);
				let mut undialed = show(command(&elsewhere.unwrap())).await;
				assert_eq!(undialed.stops(Stopped::Undialed).await.copy, None);
				undialed.leave().await;
				// The session records each cause in full, whatever its view is told.
				assert_eq!(
					trouble.borrow()[1..],
					["follow a live object", "reach a followed live object's host"]
				);
				drop((crowd, throng_link));
				gathered.close(PendingWork::Cancel).await.unwrap();
				joined.close(PendingWork::Cancel).await.unwrap();
				throng.close(PendingWork::Cancel).await.unwrap();

				// The connection a follow came over ends. The copy stays, and
				// the view reads that its host cannot be reached. The command
				// was followed until now, through the other link's retired copy
				// and the pause.
				dialed.close(PendingWork::Cancel).await.unwrap();
				accepted.close(PendingWork::Cancel).await.unwrap();
				let lost = running.stops(Stopped::Unreachable).await;
				assert_eq!(at(&lost), Some(written));
				resumed.stops(Stopped::Unreachable).await;

				// A closing session lets everything go and follows nothing more.
				// A read that waits is refused by its hold, and one that arrives
				// after is refused where the session admits it.
				reader.close().await.unwrap();
				for view in [&mut running, &mut kept] {
					view.refused().await;
				}
				assert!(page.live_following(&command(&command_link)).await.is_err());

				drop((running, resumed, kept, unnamed, mistaken));
				drop((page, seen, access));
				drop((desk, process, source, control, slow_link, to));
				came.close(PendingWork::Cancel).await.unwrap();
				met.close(PendingWork::Cancel).await.unwrap();
				slow.close(PendingWork::Cancel).await.unwrap();
				reading.close().await;
				hosting.owner.close().await.unwrap();
				hosting.close().await;
			})
			.await
			.expect("live following proof deadline");
		})
		.await;
}
