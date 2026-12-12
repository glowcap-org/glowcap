//! Follow the current provider reports for one hosted session view.
use super::{Disposition, Env, HOSTING_DEADLINE, Handle, One, Reported, Rooms, Thread, watch, within};
use rooms_application::live::Live;

pub(super) struct Following {
	pub(super) handle: Handle,
	reported: watch::Receiver<Reported>,
	source: watch::Receiver<bool>,
}

pub(super) struct Reporting(watch::Sender<bool>);

impl Reporting {
	pub(super) fn stop(&self) {
		self.0.send_replace(true);
	}

	pub(super) async fn settled(&self) {
		self.0.closed().await;
	}
}

impl Following {
	pub(super) fn new(handle: Handle, reported: watch::Receiver<Reported>) -> (Reporting, Self) {
		let (reporting, source) = watch::channel(false);
		(
			Reporting(reporting),
			Self {
				handle,
				reported,
				source,
			},
		)
	}
}

impl One {
	pub(super) fn set_watch(&mut self, watch: &super::Watch) {
		if !self.watch.reported.same_channel(&watch.reported) {
			self.watch = watch.clone();
			self.reporting.0.send_modify(|_| {});
		}
	}
}

/// Each view has one publisher across process replacements. It settles an
/// issued change before taking reports from a new process.
pub(super) async fn follow<R: Rooms>(env: &Env<'_, R>, following: Following) {
	let Following {
		handle,
		mut reported,
		mut source,
	} = following;
	let shown = &env.shown_threads;
	let mut observing = true;
	reported.mark_changed();
	loop {
		tokio::select! {
			biased;
			change = source.changed() => {
				if change.is_err() || *source.borrow_and_update() {
					return;
				}
				let next = shown
					.held
					.borrow()
					.iter()
					.find(|one| one.handle == handle)
					.map(|one| one.watch.reported.clone());
				let Some(next) = next else { return };
				reported = next;
				reported.mark_changed();
				observing = true;
				continue;
			}
			change = reported.changed(), if observing => {
				if change.is_err() {
					observing = false;
					continue;
				}
			}
		}
		let latest = reported.borrow_and_update().clone();
		let sent = send(env, handle, &source, &latest).await;
		if let Err(error) = sent {
			env.store
				.log(&format!("the agent's session stops being shown: {error}"));
			let mut held = shown.held.borrow_mut();
			if let Some(at) = held.iter().position(|one| one.handle == handle) {
				shown.retire(held.remove(at), Disposition::Withdraw);
			}
			return;
		}
	}
}

/// Send each reported part that differs from the held view. A part the kind
/// refuses is not sent and the object keeps what it held.
async fn send<R: Rooms>(
	env: &Env<'_, R>,
	handle: Handle,
	source: &watch::Receiver<bool>,
	latest: &Reported,
) -> Result<(), String> {
	let changes = {
		let held = env.shown_threads.held.borrow();
		let Some(one) = held.iter().find(|one| one.handle == handle) else {
			return Ok(());
		};
		latest.changes(&one.thread)
	};
	for change in changes {
		if source.has_changed().unwrap_or(true) {
			return Ok(());
		}
		let fit = {
			let held = env.shown_threads.held.borrow();
			let Some(one) = held.iter().find(|one| one.handle == handle) else {
				return Ok(());
			};
			one.thread.fit(&change)
		};
		if let Err(refusal) = fit {
			// tolerant: the object keeps the part as it was, and the next
			// report that fits replaces it.
			env.store
				.log(&format!("the agent reported what its session cannot show: {refusal}"));
			continue;
		}
		within(HOSTING_DEADLINE, env.rooms.change::<Thread>(handle, &change))
			.await
			.map_err(|error| error.message)?;
		let mut held = env.shown_threads.held.borrow_mut();
		let Some(one) = held.iter_mut().find(|one| one.handle == handle) else {
			return Ok(());
		};
		one.thread.apply(change).map_err(|error| error.to_string())?;
	}
	Ok(())
}

#[cfg(all(test, feature = "test-support"))]
mod tests;
