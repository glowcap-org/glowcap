//! Browser inboxes follow exact managed registrations and the shared session feeds.
use super::super::cleanup;
use super::*;
use crate::abort::stopped;
use crate::signaling::Listener;
use glowcap::{DialOrigin, HintValue, Locator};
use rooms_glowcap::{
	client::{Deadline, directory::signaling::Route},
	routes::Address,
};
use rooms_runtime::Error as RuntimeError;
use rooms_runtime::session::managed::{SessionChanges, SignalingRegistration};
use std::{
	cell::RefCell,
	collections::BTreeMap,
	rc::{Rc, Weak},
};
use tokio::{sync::watch, task::JoinSet};

#[derive(Default)]
pub(in crate::session) struct Routes(RefCell<BTreeMap<String, Entry>>);
struct Entry {
	authority: String,
	route: Route<Platform>,
}
impl Routes {
	pub fn select(&self, target: &Locator, origin: &DialOrigin) -> Result<Route<Platform>> {
		let entries = self.0.borrow();
		let hint = match target.hints.get("signaling-directory") {
			Some(HintValue::String(value)) => Some(
				Address::directory(value)
					.map_err(RuntimeError::from)?
					.ok_or_else(|| RuntimeError::invalid("Invalid signaling directory"))?
					.authority,
			),
			None => None,
			_ => return Err(RuntimeError::invalid("Invalid signaling directory hint")),
		};
		let mut matching = entries.values().filter(|entry| {
			if hint.as_ref().is_some_and(|hint| hint != &entry.authority) {
				return false;
			}
			match origin {
				DialOrigin::Explicit => hint.is_some(),
				DialOrigin::Pending {
					introducer: Some(source),
					..
				} => entry
					.route
					.session()
					.is_some_and(|session| session.same_session(source)),
				_ => false,
			}
		});
		let selected = matching
			.next()
			.ok_or_else(|| RuntimeError::invalid("No held managed signaling registration for this route"))?;
		if matching.next().is_some() {
			return Err(RuntimeError::invalid("The managed signaling route is ambiguous"));
		}
		Ok(selected.route.clone())
	}
}
pub(super) struct Owner {
	stop: watch::Sender<bool>,
	ended: watch::Receiver<Option<Result<()>>>,
}
impl Owner {
	pub fn start(environment: &Rc<Environment>, changes: SessionChanges) -> Self {
		let (stop, stopping) = watch::channel(false);
		let (finished, ended) = watch::channel(None);
		let environment = Rc::downgrade(environment);
		let shutdown = stop.clone();
		tokio::task::spawn_local(async move {
			finished.send_replace(Some(run(environment, changes, stopping, shutdown).await));
		});
		Self { stop, ended }
	}
	pub async fn close(&self) -> Result<()> {
		self.stop.send_replace(true);
		super::super::retirement::settled(&mut self.ended.clone()).await
	}
}
impl Drop for Owner {
	fn drop(&mut self) {
		self.stop.send_replace(true);
	}
}
enum Preparation {
	Running,
	Refused(Refused),
}
/// A directory whose inbox could not be prepared, and when to try it again.
struct Refused {
	selected: workspace::SignalingSelection,
	delay: u32,
	due: u64,
}
const FIRST_RETRY_MS: u32 = 1_000;
const LONGEST_RETRY_MS: u32 = 30_000;
async fn run(
	embedding: Weak<Environment>,
	mut changes: SessionChanges,
	mut stop: watch::Receiver<bool>,
	shutdown: watch::Sender<bool>,
) -> Result<()> {
	let mut held = BTreeMap::<String, Preparation>::new();
	let mut workers = JoinSet::new();
	let mut outcome = Ok(());
	loop {
		if *stop.borrow() {
			break;
		}
		let Some(environment) = embedding.upgrade() else {
			break;
		};
		let reconciled = async {
			let owner = owner(&environment)?;
			// The directory is asked below without this lock, so one that is
			// slow to answer holds up nothing else the session does.
			let (session, snapshot) = {
				let opened = owner.opened.lock().await;
				let snapshot = opened
					.workspace()
					.map_err(RuntimeError::from)?
					.snapshot()
					.await
					.map_err(RuntimeError::from)?;
				(opened.session().clone(), snapshot)
			};
			// A refused preparation waits its turn. Replacing or removing its
			// row ends the wait.
			// Running registrations retain their own shared retirement barrier.
			held.retain(|_, state| match state {
				Preparation::Running => true,
				Preparation::Refused(refused) => refused.selected.matches(&snapshot.intent),
			});
			for row in snapshot.intent.directories.as_slice() {
				let Some(selected) = workspace::SignalingSelection::directory(row) else {
					continue;
				};
				let id = row
					.id
					.text()
					.as_str()
					.ok_or_else(|| RuntimeError::invalid("Invalid directory ID"))?
					.to_owned();
				// A successor cannot file an inbox until the old listener has joined.
				let delay = match held.get(&id) {
					Some(Preparation::Running) => continue,
					Some(Preparation::Refused(refused)) if refused.due > environment.platform.monotonic_millis() => {
						continue;
					}
					Some(Preparation::Refused(refused)) => (refused.delay * 2).min(LONGEST_RETRY_MS),
					None => FIRST_RETRY_MS,
				};
				let prepared = async {
					let source = session.directory_source(row).await?;
					let location = source
						.directory_reader()
						.await?
						.advertised_location()
						.await
						.map_err(RuntimeError::from)?;
					let authority = Address::directory(&location)
						.map_err(RuntimeError::from)?
						.ok_or_else(|| RuntimeError::invalid("Invalid advertised directory"))?
						.authority;
					let registration = session.signaling_registration(row).await?;
					Ok::<_, RuntimeError>((authority, registration))
				}
				.await;
				match prepared {
					Ok((authority, registration)) => {
						held.insert(id.clone(), Preparation::Running);
						let services = Services {
							platform: environment.platform.clone(),
							routes: environment.managed_signaling.clone(),
							ice: environment.ice.clone(),
							admission: environment.incoming.admission(),
							trouble: environment.trouble.clone(),
						};
						let stopping = stop.clone();
						workers.spawn_local(async move {
							let result = listen(&id, authority, registration, services, stopping).await;
							(id, result)
						});
					}
					Err(error) => {
						let due = environment.platform.monotonic_millis() + u64::from(delay);
						let first = held
							.insert(id, Preparation::Refused(Refused { selected, delay, due }))
							.is_none();
						// One report per outage. The tries after it are the same news.
						if first {
							environment.trouble.report("Managed signaling", &error);
						}
					}
				}
			}
			Ok::<_, RuntimeError>(())
		}
		.await;
		if let Err(error) = reconciled {
			environment.trouble.report("Managed signaling", &error);
		}
		let now = environment.platform.monotonic_millis();
		let retry = held
			.values()
			.filter_map(|state| match state {
				Preparation::Running => None,
				Preparation::Refused(refused) => Some(refused.due.saturating_sub(now)),
			})
			.min()
			.map(|wait| gloo_timers::future::TimeoutFuture::new(wait.min(LONGEST_RETRY_MS.into()) as u32));
		drop(environment);
		tokio::select! { biased;
			() = stopped(&mut stop) => break,
			() = async { match retry { Some(retry) => retry.await, None => std::future::pending().await } } => {},
			changed = changes.changed() => {
				if let Err(error) = changed
					&& let Some(environment) = embedding.upgrade()
				{
					environment.trouble.report("Managed signaling changes", &error);
				}
			},
			ended = workers.join_next(), if !workers.is_empty() => {
				match ended {
					Some(Ok((id, result))) => { held.remove(&id); cleanup::retain(&mut outcome, result); },
					Some(Err(error)) => { cleanup::retain(&mut outcome, Err(RuntimeError::platform(error))); break; },
					None => unreachable!("nonempty signaling workers"),
				}
			},
		}
	}
	// Each worker owns its registrations and accepted-peer rejection barriers.
	// Request shutdown together, then join before closing the Loam attachment.
	if let Some(environment) = embedding.upgrade() {
		environment.managed_signaling.0.borrow_mut().clear();
	}
	shutdown.send_replace(true);
	while let Some(ended) = workers.join_next().await {
		match ended {
			Ok((_, result)) => cleanup::retain(&mut outcome, result),
			Err(error) => cleanup::retain(&mut outcome, Err(RuntimeError::platform(error))),
		}
	}
	outcome
}
/// The application services one listening worker shares with its siblings.
struct Services {
	platform: Platform,
	routes: Rc<Routes>,
	ice: crate::ice::Source,
	admission: super::super::peers::Admission,
	trouble: super::super::TroubleReporter,
}
async fn listen(
	id: &str,
	authority: String,
	mut registration: SignalingRegistration<Platform>,
	services: Services,
	mut stop: watch::Receiver<bool>,
) -> Result<()> {
	let Services {
		platform,
		routes,
		ice,
		admission,
		trouble,
	} = services;
	let mut rejections = JoinSet::new();
	let mut delay = FIRST_RETRY_MS;
	let mut result = loop {
		if *stop.borrow() {
			break Ok(());
		}
		let route = registration.route().clone();
		if let Some(Err(error)) = registration.status() {
			trouble.report("Managed signaling", &error);
			registration.retry();
		}
		let result = match Listener::open(route.clone(), glowcap::HANDSHAKE_TIMEOUT).await {
			Ok(listener) => {
				let opened = platform.monotonic_millis();
				routes.0.borrow_mut().insert(
					id.to_owned(),
					Entry {
						authority: authority.clone(),
						route,
					},
				);
				let fresh = ice.clone();
				let accepting = admission.clone();
				let reporting = trouble.clone();
				let (pressure, mut pressured) = watch::channel(false);
				let report = listener.serve_report(
                    move || { let ice = fresh.clone(); async move { ice.configuration().await.map_err(crate::signaling::Error::Ice) } },
                    async { tokio::select! { () = registration.retired() => {}, () = stopped(&mut stop) => {}, () = stopped(&mut pressured) => {} } },
                    |accepted| {
                        match accepted {
                            Ok(session) => if let Err(refused) = accepting.offer(session) {
                                pressure.send_replace(true);
                                if refused.capacity { reporting.report("Managed signaling", &RuntimeError::busy("Incoming connection capacity is exhausted")); }
                                rejections.spawn_local(async move { refused.session.close(glowcap::PendingWork::Cancel).await.map_err(RuntimeError::from) });
                            },
                            Err(error) => reporting.report("Managed signaling", &RuntimeError::from(error)),
                        }
                    },
                ).await;
				routes.0.borrow_mut().remove(id);
				// One that stood past the longest wait was well. One that ends
				// as soon as it opens keeps waiting longer.
				if platform.monotonic_millis().saturating_sub(opened) >= u64::from(LONGEST_RETRY_MS) {
					delay = FIRST_RETRY_MS;
				}
				if let Err(error) = report.activity {
					trouble.report("Managed signaling", &RuntimeError::from(error));
				}
				report.retirement.map_err(RuntimeError::from)
			}
			Err(error) => {
				trouble.report("Managed signaling", &RuntimeError::from(error));
				Ok(())
			}
		};
		let mut result = result;
		while let Some(ended) = rejections.join_next().await {
			cleanup::retain(
				&mut result,
				ended.map_err(RuntimeError::platform).and_then(|result| result),
			);
		}
		if *stop.borrow() {
			break result;
		}
		if result.is_err() {
			break result;
		}
		tokio::select! { biased;
			() = stopped(&mut stop) => break Ok(()),
			() = registration.retired() => break Ok(()),
			() = gloo_timers::future::TimeoutFuture::new(delay) => {},
		}
		delay = (delay * 2).min(LONGEST_RETRY_MS);
	};
	routes.0.borrow_mut().remove(id);
	cleanup::retain(&mut result, registration.close().await);
	while let Some(ended) = rejections.join_next().await {
		cleanup::retain(
			&mut result,
			ended.map_err(RuntimeError::platform).and_then(|result| result),
		);
	}
	result
}
