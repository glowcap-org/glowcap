//! The session process's filesystem custody of private session bootstrap metadata. The directory lease
//! survives every persisted stage. Opening never imports retired grant documents.
use super::{Directory, StorageError, atomic, read};
use crate::HostPlatform;
use glowcap::{
	Host, Result,
	loam::{self, Limits, OpenMode, Sqlite, Store},
};
use rooms_runtime::session::managed::{Bootstrap, BootstrapOptions, COLLECTION_GROWTH_BYTES, Opened, schemas};
use std::{
	future::Future,
	num::NonZeroUsize,
	path::Path,
	pin::pin,
	sync::{
		Arc,
		atomic::{AtomicBool, Ordering},
	},
};

const METADATA: &str = "rooms-bootstrap";
const STORE: &str = "loam";
const RECOVERY_RESERVE: usize = 8 * 1024 * 1024;
const STARTUP_STEPS: usize = 4096;
#[cfg(test)]
mod tests;

/// Exclusive session-directory ownership, acquired before startup mirrors or
/// private metadata can be changed.
pub struct Custody {
	directory: Arc<Directory>,
}
impl Custody {
	/// Acquire exclusive ownership before changing this session's startup files.
	pub fn acquire(path: &Path) -> Result<Self> {
		Ok(Self {
			directory: Arc::new(Directory::open(path.to_owned(), ".rooms-session.lock").map_err(storage)?),
		})
	}
	pub fn directory(&self) -> &Arc<Directory> {
		&self.directory
	}
	/// Load or initialize private metadata while retaining exclusive ownership.
	pub fn prepare(self) -> Result<Prepared> {
		self.load(true)
	}
	fn load(self, initialize: bool) -> Result<Prepared> {
		let directory = self.directory;
		for name in [
			"session.json",
			"effects.json",
			"grants.json",
			"loam/data.mdb",
			"loam/lock.mdb",
		] {
			if directory
				.path()
				.join(name)
				.try_exists()
				.map_err(|error| storage(error.into()))?
			{
				return Err(loam::refusal(format!(
					"Rooms session directory {} contains retired storage ({name}); back up the entire session directory and choose a fresh session-state directory; current sessions use SQLite",
					directory.path().display(),
				)));
			}
		}
		let bootstrap = match read(&directory.path().join(METADATA), Bootstrap::BYTES).map_err(storage)? {
			Some(bytes) => Bootstrap::decode(
				bytes
					.try_into()
					.map_err(|_| loam::refusal("invalid Rooms bootstrap length"))?,
			)?,
			None if !initialize => return Err(loam::refusal("missing session bootstrap")),
			None => {
				if directory
					.path()
					.join(STORE)
					.try_exists()
					.map_err(|error| storage(error.into()))?
				{
					return Err(loam::refusal(
						"Rooms Store exists without its private bootstrap metadata",
					));
				}
				let mut random = [0; 64];
				getrandom::fill(&mut random).map_err(|error| loam::refusal(error.to_string()))?;
				let bootstrap = Bootstrap {
					seed: random[..32]
						.try_into()
						.map_err(|_| loam::refusal("bootstrap seed draw has the wrong length"))?,
					store_identity: random[32..48]
						.try_into()
						.map_err(|_| loam::refusal("bootstrap Store identity draw has the wrong length"))?,
					owner_identity: random[48..]
						.try_into()
						.map_err(|_| loam::refusal("bootstrap owner identity draw has the wrong length"))?,
					anchor: None,
				};
				persist(&directory, bootstrap)?;
				bootstrap
			}
		};
		Ok(Prepared {
			directory,
			bootstrap,
			collection_steps: STARTUP_STEPS,
		})
	}
}
/// Fixed startup metadata and its directory lease. Preparation finishes before
/// traffic is admitted. The atomic writer borrows the fixed encoded buffer.
pub struct Prepared {
	directory: Arc<Directory>,
	bootstrap: Bootstrap,
	/// Work in one startup collection batch.
	collection_steps: usize,
}
/// What startup collection tells the process that owns the session. It runs
/// before any connection is accepted and can take minutes on a large store.
#[derive(Debug)]
pub enum Recovery {
	/// Collection of this many record bytes has begun.
	Collecting(u64),
	/// Collection ended on this cause. The session opens on the records as
	/// they are and collects them while it runs.
	Failed(rooms_runtime::Error),
}
impl Prepared {
	pub fn open(path: &Path) -> Result<Self> {
		Custody::acquire(path)?.prepare()
	}
	/// Inspection of a stopped session must never bootstrap a replacement.
	pub fn existing(path: &Path) -> Result<Self> {
		let prepared = Custody::acquire(path)?.load(false)?;
		if prepared.bootstrap.anchor.is_none() {
			return Err(loam::refusal("unconfirmed session bootstrap"));
		}
		Ok(prepared)
	}
	pub fn seed(&self) -> [u8; 32] {
		self.bootstrap.seed
	}
	pub fn directory(&self) -> &Arc<Directory> {
		&self.directory
	}
	pub async fn released(
		&self,
		host: &Host,
		limits: Limits,
		capacity_bytes: usize,
	) -> Result<rooms_runtime::session::managed::ReleaseState> {
		let anchor = self
			.bootstrap
			.anchor
			.ok_or_else(|| loam::refusal("missing startup anchor"))?;
		let store = self
			.store(limits, capacity_bytes)
			.map_err(|_| loam::refusal("cannot open stopped session"))?;
		rooms_runtime::session::managed::inspect_release(store, host, anchor, HostPlatform).await
	}
	fn store(&self, limits: Limits, capacity_bytes: usize) -> core::result::Result<Store, rooms_runtime::Error> {
		let path = self.directory.path().join(STORE);
		if !path.try_exists().map_err(|error| storage(error.into()))? {
			if self.bootstrap.anchor.is_some() {
				return Err(rooms_runtime::Error::storage_message("anchored Rooms Store is missing"));
			}
			std::fs::create_dir(&path).map_err(|error| storage(error.into()))?;
			std::fs::File::open(&path)
				.and_then(|file| file.sync_all())
				.map_err(|error| storage(error.into()))?;
			self.directory.sync().map_err(|error| storage(error.into()))?;
		}
		let mode = if self.bootstrap.anchor.is_none() {
			OpenMode::Bootstrap
		} else {
			OpenMode::Open
		};
		Ok(Store::open(
			Sqlite {
				path,
				identity: self.bootstrap.store_identity,
				mode,
				capacity_bytes,
			},
			&schemas(),
			limits,
		)?)
	}
	/// A file already at its full size has no space for marks before the
	/// first deletion, so recovery alone requests extra pages. SQLite can reuse those pages on
	/// later opens even when they exceed the requested foreground limit.
	///
	/// Returns the store and whether its records still await a collection. A
	/// collection that fails is no reason to refuse the session: the store
	/// answers for its own health when it reopens.
	async fn start_store(
		&self,
		limits: Limits,
		capacity_bytes: usize,
		recovery: impl Fn(Recovery),
		halt: impl Future<Output = ()>,
	) -> core::result::Result<Option<(Store, bool)>, rooms_runtime::Error> {
		let mut store = self.store(limits, capacity_bytes)?;
		let stored = store.record_bytes()?;
		if self.bootstrap.anchor.is_none() || stored < COLLECTION_GROWTH_BYTES {
			return Ok(Some((store, false)));
		}
		store.close()?;
		recovery(Recovery::Collecting(stored));
		let (halted, collected) = self.reclaim(limits, capacity_bytes, halt).await;
		let uncollected = match collected {
			Ok(()) => false,
			Err(cause) => {
				recovery(Recovery::Failed(cause));
				true
			}
		};
		// A halt ends the start whatever the collection answered, because
		// its future has resolved and no later owner can wait on it again.
		if halted {
			return Ok(None);
		}
		Ok(Some((self.store(limits, capacity_bytes)?, uncollected)))
	}

	/// Collect until the cycle ends or `halt` resolves. Answers whether the
	/// halt resolved, beside what the collection answered. A halt is seen
	/// between batches, and the store closes either way.
	async fn reclaim(
		&self,
		limits: Limits,
		capacity_bytes: usize,
		halt: impl Future<Output = ()>,
	) -> (bool, core::result::Result<(), rooms_runtime::Error>) {
		// Keep exclusive custody even if the opening future is cancelled.
		let directory = Arc::clone(&self.directory);
		let identity = self.bootstrap.store_identity;
		let steps = self.collection_steps;
		let halted = Arc::new(AtomicBool::new(false));
		let stop = Arc::clone(&halted);
		let mut collecting = pin!(tokio::task::spawn_blocking(move || {
			let engine = Sqlite {
				path: directory.path().join(STORE),
				identity,
				mode: OpenMode::Open,
				capacity_bytes: capacity_bytes
					.checked_add(RECOVERY_RESERVE)
					.ok_or_else(|| loam::refusal("session storage capacity overflow"))?,
			};
			let mut store = Store::open(engine, &schemas(), limits)?;
			loop {
				match store.collect(steps) {
					Ok(true) if !stop.load(Ordering::Relaxed) => continue,
					Ok(_) => return store.close(),
					Err(error) => return Err(error.with_cleanup(store.close())),
				}
			}
		}));
		let mut halt = pin!(halt);
		let collected = std::future::poll_fn(|context| {
			// A resolved halt is never polled again.
			if !halted.load(Ordering::Relaxed) && halt.as_mut().poll(context).is_ready() {
				halted.store(true, Ordering::Relaxed);
			}
			collecting.as_mut().poll(context)
		})
		.await
		.map_err(rooms_runtime::Error::platform)
		.and_then(|closed| closed.map_err(Into::into));
		(halted.load(Ordering::Relaxed), collected)
	}

	/// Opens the session's SQLite store under explicit physical and resident
	/// budgets. A confirmed anchor cannot create a missing Store. Unknown open
	/// outcomes are refused and keep the metadata for an exact next attempt.
	/// `recovery` hears a startup collection begin and fail. A `halt` that
	/// resolves during that collection ends the start with `None`.
	pub async fn start(
		self,
		host: Host,
		limits: Limits,
		capacity_bytes: usize,
		live_capacity: u32,
		recovery: impl Fn(Recovery),
		halt: impl Future<Output = ()>,
	) -> core::result::Result<Option<Session>, rooms_runtime::Error> {
		let Some((store, count_stored)) = self.start_store(limits, capacity_bytes, recovery, halt).await? else {
			return Ok(None);
		};
		let directory = self.directory;
		let opened = self
			.bootstrap
			.open(
				store,
				host,
				HostPlatform,
				BootstrapOptions {
					reply_bytes: NonZeroUsize::new(limits.forward_reply_bytes)
						.ok_or_else(|| loam::refusal("Rooms reply budget is zero"))?,
					live_capacity,
					initial_connection: rooms_application::content::session::workspace::Connection::Relay,
					count_stored,
					publish_original: true,
				},
				|bootstrap| std::future::ready(persist(&directory, bootstrap)),
			)
			.await?;
		Ok(Some(Session {
			opened,
			_directory: directory,
		}))
	}
}
/// Session storage and its directory lease retire in dependency order. Held
/// transports may share the lease through `Prepared::directory` while listening.
pub struct Session {
	pub opened: Opened<HostPlatform>,
	_directory: Arc<Directory>,
}
fn persist(directory: &Directory, bootstrap: Bootstrap) -> Result<()> {
	atomic::replace(directory, METADATA, [&bootstrap.encode()[..]])
		.map_err(|error| loam::refusal(format!("Rooms bootstrap persistence refused: {error:?}")))
}
fn storage(error: StorageError) -> glowcap::Error {
	loam::refusal(error.to_string())
}
