//! Physical storage, deadlines, and the control powers a scenario derives, for
//! the same receipt scenario on both hosts.
#[cfg(not(target_arch = "wasm32"))]
use glowcap::loam::OpenMode;
use glowcap::{
	Ref,
	loam::{Attachment, ControlPowers, Limits, Policy, PolicyValue, Resource, Schema, Store},
};
use rooms_glowcap::client::Deadline;
use std::{
	cell::{Cell, RefCell},
	rc::Rc,
};

/// Every control power, with the policy ceiling pinned to `terms`.
pub(super) fn full_control(terms: PolicyValue) -> ControlPowers {
	ControlPowers {
		policy_ceiling: Some(terms),
		pause: true,
		resume: true,
		revoke: true,
		..Default::default()
	}
}
#[derive(Clone, Default)]
pub(super) struct Platform {
	/// While set, every bounded wait also expires after this many
	/// milliseconds. Clearing it lifts the short bound from waits still in
	/// flight, so a worker that progressed before the test task resumed never
	/// reports a deadline the test meant for the step it was driving.
	pub deadline_ms: Rc<Cell<Option<u64>>>,
	/// While set, every bounded wait's deadline counts from the moment a
	/// write parks at this gate, so a scenario that expects a parked request
	/// to expire never races the timer against the write itself.
	pub deadline_after_parking: Rc<RefCell<Option<super::gate::Gate>>>,
	/// While set, every bounded wait has expired: one in flight ends when this
	/// is set, and one that starts while it stays set ends at once. A scenario
	/// sets it once its request waits where it means the deadline to land.
	pub expired: Suspension,
	pub suspended: Suspension,
	pub observation_suspended: Suspension,
	pub refuse_observation: Rc<Cell<bool>>,
	pub refused_observations: Rc<Cell<usize>>,
	/// While set, `expired` and `refuse_observation` reach only the bounded
	/// waits whose result type's name holds this text, so a scenario names
	/// the one observation it means to end and the others run. `expired`
	/// reads it when the expiry lands, so a wait already in flight is judged
	/// by the target named then. `refuse_observation` reads it as a wait
	/// starts.
	pub only: Rc<Cell<Option<&'static str>>>,
	/// How many bounded waits `expired` ended.
	pub expired_waits: Rc<Cell<usize>>,
	/// While set, the next `stalling` bounded waits `only` names wait with it,
	/// and their deadline counts only once it is cleared, so those requests
	/// stall without their outcome reading unknown and later ones are answered.
	pub stalled: Suspension,
	/// How many more named waits `stalled` holds.
	pub stalling: Rc<Cell<usize>>,
	/// How many bounded waits `only` named have started.
	pub named_waits: Rc<Cell<usize>>,
	/// While set, bounded waits expire on this scenario clock. A fixture
	/// advances it when the operation under observation reaches the room.
	pub clock_ms: Rc<RefCell<Option<tokio::sync::watch::Sender<u64>>>>,
	/// How many waits on `clock_ms` hold a request rather than a timer. A
	/// request in flight when the clock moves past its bound ends unanswered,
	/// so a scenario moves the clock once this is zero.
	pub clock_requests: Rc<Cell<usize>>,
	pub fail_wall: Rc<Cell<bool>>,
	/// How far the monotonic clock reads past real time, so a scenario
	/// passes a bound without waiting it out. It only grows.
	pub ahead_ms: Rc<Cell<u64>>,
	pub tasks: Rc<RefCell<Vec<tokio::task::AbortHandle>>>,
}
/// Suspension waits for a state change. Self-waking microtasks can prevent a
/// browser from running the IndexedDB callbacks and timers that own progress.
#[derive(Clone)]
pub(super) struct Suspension(tokio::sync::watch::Sender<bool>);
impl Default for Suspension {
	fn default() -> Self {
		Self(tokio::sync::watch::channel(false).0)
	}
}
impl Suspension {
	pub fn set(&self, suspended: bool) {
		self.0.send_replace(suspended);
	}
	pub(super) async fn wait(&self) {
		let mut state = self.0.subscribe();
		while *state.borrow_and_update() {
			state.changed().await.expect("suspension retains its sender");
		}
	}
	async fn until_set(&self) {
		let mut state = self.0.subscribe();
		while !*state.borrow_and_update() {
			state.changed().await.expect("suspension retains its sender");
		}
	}
}
impl rooms_glowcap::client::Tasks for Platform {
	type Task = rooms_runtime::platform::OwnedTask;
	fn spawn(&self, work: impl core::future::Future<Output = ()> + 'static) -> rooms_runtime::platform::OwnedTask {
		let suspended = self.suspended.clone();
		let task = rooms_runtime::platform::OwnedTask::spawn_local(async move {
			suspended.wait().await;
			work.await;
		});
		self.tasks.borrow_mut().push(task.abort_handle());
		task
	}
}
impl Deadline for Platform {
	fn monotonic_millis(&self) -> u64 {
		#[cfg(not(target_arch = "wasm32"))]
		let now = rooms_platform::HostPlatform.monotonic_millis();
		#[cfg(target_arch = "wasm32")]
		let now = rooms_browser::platform::Platform::new().unwrap().monotonic_millis();
		now + self.ahead_ms.get()
	}
	async fn within<T>(&self, ms: u64, work: impl core::future::Future<Output = T>) -> Option<T> {
		if self.targets::<T>() && self.refuse_observation.get() {
			self.refused_observations.set(self.refused_observations.get() + 1);
			return None;
		}
		tokio::select! {
			biased;
			() = async {
				// `only` is read when the expiry lands, so a wait that began
				// before the scenario named its target is spared too.
				loop {
					self.expired.until_set().await;
					if self.targets::<T>() {
						break;
					}
					self.expired.wait().await;
				}
			} => {
				self.expired_waits.set(self.expired_waits.get() + 1);
				None
			}
			result = async {
				if self.only.get().is_some() && self.targets::<T>() {
					self.named_waits.set(self.named_waits.get() + 1);
					if let Some(left) = self.stalling.get().checked_sub(1) {
						self.stalling.set(left);
						self.stalled.wait().await;
					}
				}
				self.observe(ms, work).await
			} => result,
		}
	}
}
impl Platform {
	fn targets<T>(&self) -> bool {
		self.only
			.get()
			.is_none_or(|name| std::any::type_name::<T>().contains(name))
	}
	async fn observe<T>(&self, ms: u64, work: impl core::future::Future<Output = T>) -> Option<T> {
		self.observation_suspended.wait().await;
		tokio::pin!(work);
		if let Some(short) = self.deadline_ms.get() {
			if let Some(result) = self.bounded(short, work.as_mut()).await {
				return Some(result);
			}
			if self.deadline_ms.get().is_some() {
				return None;
			}
		}
		self.bounded(ms, work).await
	}
	async fn bounded<T>(&self, ms: u64, work: impl core::future::Future<Output = T>) -> Option<T> {
		let clock = self.clock_ms.borrow().as_ref().map(|clock| clock.subscribe());
		if let Some(mut clock) = clock {
			let end = *clock.borrow() + ms;
			let _request = (std::any::type_name::<T>() != "()").then(|| Counted::new(&self.clock_requests));
			return tokio::select! {
				biased;
				_ = clock.wait_for(|now| *now >= end) => None,
				result = work => Some(result),
			};
		}
		let parking = self.deadline_after_parking.borrow().clone();
		match parking {
			None => within(ms, work).await,
			Some(gate) => tokio::select! {
				result = work => Some(result),
				() = async {
					gate.parked().await;
					within(ms, core::future::pending::<()>()).await;
				} => None,
			},
		}
	}
}
impl rooms_runtime::clock::Clock for Platform {
	#[cfg(not(target_arch = "wasm32"))]
	type Instant = tokio::time::Instant;
	#[cfg(target_arch = "wasm32")]
	type Instant = std::time::Duration;
	fn now(&self) -> Self::Instant {
		#[cfg(not(target_arch = "wasm32"))]
		{
			tokio::time::Instant::now()
		}
		#[cfg(target_arch = "wasm32")]
		{
			rooms_runtime::clock::Clock::now(&rooms_browser::platform::Platform::new().unwrap())
		}
	}
	async fn sleep_until(&self, at: Self::Instant) {
		#[cfg(not(target_arch = "wasm32"))]
		tokio::time::sleep_until(at).await;
		#[cfg(target_arch = "wasm32")]
		rooms_runtime::clock::Clock::sleep_until(&rooms_browser::platform::Platform::new().unwrap(), at).await;
	}
}
impl rooms_runtime::wall_clock::WallClock for Platform {
	fn unix_millis(&self) -> core::result::Result<u64, rooms_runtime::wall_clock::Error> {
		if self.fail_wall.get() {
			return Err(rooms_runtime::wall_clock::Error::BeforeEpoch);
		}
		#[cfg(not(target_arch = "wasm32"))]
		{
			Ok(std::time::SystemTime::now()
				.duration_since(std::time::UNIX_EPOCH)
				.unwrap()
				.as_millis()
				.try_into()
				.unwrap())
		}
		#[cfg(target_arch = "wasm32")]
		{
			rooms_runtime::wall_clock::WallClock::unix_millis(&rooms_browser::platform::Platform::new().unwrap())
		}
	}
}
/// One count held in `Counted::new`'s counter until it drops.
struct Counted(Rc<Cell<usize>>);
impl Counted {
	fn new(count: &Rc<Cell<usize>>) -> Self {
		count.set(count.get() + 1);
		Self(count.clone())
	}
}
impl Drop for Counted {
	fn drop(&mut self) {
		self.0.set(self.0.get() - 1);
	}
}
pub(super) async fn within<T>(ms: u64, work: impl core::future::Future<Output = T>) -> Option<T> {
	#[cfg(not(target_arch = "wasm32"))]
	{
		tokio::time::timeout(std::time::Duration::from_millis(ms), work)
			.await
			.ok()
	}
	#[cfg(target_arch = "wasm32")]
	{
		rooms_browser::platform::Platform::new().unwrap().within(ms, work).await
	}
}
/// Settles `work` unless `ms` pass between two marks on `stages`, so a
/// scenario that chains stages bounds each stage, not their sum.
pub(super) async fn progressing<T>(
	ms: u64,
	stages: &tokio::sync::watch::Sender<usize>,
	work: impl core::future::Future<Output = T>,
) -> Option<T> {
	let mut marked = stages.subscribe();
	tokio::pin!(work);
	loop {
		tokio::select! {
			biased;
			result = &mut work => return Some(result),
			mark = within(ms, marked.changed()) => if !matches!(mark, Some(Ok(()))) {
				return None;
			},
		}
	}
}

pub(super) struct Database {
	#[cfg(not(target_arch = "wasm32"))]
	directory: Directory,
	#[cfg(target_arch = "wasm32")]
	name: String,
}
/// Where a host database lives: a directory this proof made and removes when
/// it drops, or the parent's directory a child process reopens and leaves.
#[cfg(not(target_arch = "wasm32"))]
enum Directory {
	Owned(rooms_testing::scratch::Scratch),
	Reopened(std::path::PathBuf),
}
#[cfg(target_arch = "wasm32")]
thread_local! {
	static NEXT_DATABASE: Cell<u64> = const { Cell::new(0) };
}
impl Database {
	#[cfg(not(target_arch = "wasm32"))]
	pub fn at(path: std::path::PathBuf) -> Self {
		Self {
			directory: Directory::Reopened(path),
		}
	}
	#[cfg(not(target_arch = "wasm32"))]
	pub fn path(&self) -> &std::path::Path {
		match &self.directory {
			Directory::Owned(scratch) => scratch,
			Directory::Reopened(path) => path,
		}
	}
	pub fn new(verb: &str) -> Self {
		#[cfg(not(target_arch = "wasm32"))]
		{
			Self {
				directory: Directory::Owned(rooms_testing::scratch::Scratch::create(&format!("executor-{verb}"))),
			}
		}
		#[cfg(target_arch = "wasm32")]
		{
			// Several scenarios exercise the same upstream verb. Keep physical
			// owners distinct while retaining this name for each cold reopen.
			let sequence = NEXT_DATABASE.with(|next| {
				let sequence = next.get();
				next.set(sequence + 1);
				sequence
			});
			Self {
				name: format!("rooms-session-executor-{verb}-{sequence}"),
			}
		}
	}
	pub async fn open(&self, create: bool, schemas: &[Schema], limits: Limits) -> Store {
		#[cfg(not(target_arch = "wasm32"))]
		{
			// Executor scenarios run on the engine Rooms stores in. The storage
			// proofs that reopen a store run on every disk engine.
			let mode = if create { OpenMode::Create } else { OpenMode::Open };
			crate::disk::Disk::Sqlite
				.open(self.path().to_path_buf(), [111; 16], mode, schemas, limits)
				.unwrap()
		}
		#[cfg(target_arch = "wasm32")]
		{
			Store::open(&self.name, [111; 16], create, schemas, limits)
				.await
				.unwrap()
		}
	}
	pub fn remove(self) {
		// Dropping removes the directory. The browser harness deletes its
		// databases after all owners close.
		#[cfg(not(target_arch = "wasm32"))]
		drop(self);
	}
}
pub(super) async fn create(store: &Store, policy: &Policy, schema: Schema, payload: &[u8], depth: u16) -> Resource {
	#[cfg(not(target_arch = "wasm32"))]
	{
		store
			.create_resource(policy, schema, super::session::KIND, payload, depth)
			.unwrap()
	}
	#[cfg(target_arch = "wasm32")]
	{
		store
			.create_resource(policy, schema, super::session::KIND, payload, depth)
			.await
			.unwrap()
	}
}
/// Admission precedes the storage commit. Live imports wait for the confirmed
/// lifetime instead of relying on unrelated calls to finish startup.
pub(super) async fn start_live(attachment: &Attachment, prior: Option<glowcap::loam::LiveMarker>, capacity: u32) {
	attachment.start_live(prior, capacity).await.unwrap();
}
pub(super) async fn restore(attachment: &Attachment, resource: Resource) -> (Ref, Ref) {
	attachment.restore(resource).await.unwrap()
}
pub(super) async fn close(store: &mut Store) {
	#[cfg(not(target_arch = "wasm32"))]
	store.close().unwrap();
	#[cfg(target_arch = "wasm32")]
	store.close().await.unwrap();
}

/// Whether `moved` stays false through a second of real time, for a proof
/// that something does not happen. The work that would move it runs on the
/// same thread meanwhile.
pub(super) async fn stays_still(moved: impl Fn() -> bool) -> bool {
	within(1_000, async {
		while !moved() {
			yield_turn().await;
		}
	})
	.await
	.is_none()
}
/// Let each embedding's effect callbacks run between receipt observations.
/// Browser microtask yielding alone does not admit storage or timer events.
pub(super) async fn yield_turn() {
	#[cfg(not(target_arch = "wasm32"))]
	tokio::task::yield_now().await;
	#[cfg(target_arch = "wasm32")]
	gloo_timers::future::TimeoutFuture::new(0).await;
}
