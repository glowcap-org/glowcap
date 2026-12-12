//! Follow the current provider reports for one hosted session view.
use super::{Disposition, Env, HOSTING_DEADLINE, Handle, One, Reported, Rooms, Thread, watch, within};
use rooms_application::live::Live;

pub(super) struct Following {
	handle: Handle,
	reported: watch::Receiver<Reported>,
	present: watch::Receiver<()>,
}

impl One {
	pub(super) fn follow(&mut self) -> Following {
		let (reporting, present) = watch::channel(());
		self.reporting = Some(reporting);
		Following {
			handle: self.handle,
			reported: self.watch.reported.clone(),
			present,
		}
	}
}

/// Send what the thread shown as `handle` reports until its process ends.
/// The object stands, and the session's next process follows it again.
pub(super) async fn follow<R: Rooms>(env: &Env<'_, R>, following: Following) {
	let Following {
		handle,
		mut reported,
		mut present,
	} = following;
	reported.mark_changed();
	loop {
		tokio::select! {
			biased;
			_ = present.changed() => return,
			change = reported.changed() => {
				if change.is_err() {
					return;
				}
			}
		}
		let latest = reported.borrow_and_update().clone();
		let sent = send(env, handle, &reported, &latest).await;
		if let Err(error) = sent {
			env.store
				.log(&format!("the agent's session stops being shown: {error}"));
			let shown = &env.shown_threads;
			let mut held = shown.held.borrow_mut();
			if let Some(at) = held
				.iter()
				.position(|one| one.handle == handle && one.watch.reported.same_channel(&reported))
			{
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
	source: &watch::Receiver<Reported>,
	latest: &Reported,
) -> Result<(), String> {
	let changes = {
		let held = env.shown_threads.held.borrow();
		let Some(one) = held
			.iter()
			.find(|one| one.handle == handle && one.watch.reported.same_channel(source))
		else {
			return Ok(());
		};
		latest.changes(&one.thread)
	};
	for change in changes {
		let taken = {
			let mut held = env.shown_threads.held.borrow_mut();
			let Some(one) = held
				.iter_mut()
				.find(|one| one.handle == handle && one.watch.reported.same_channel(source))
			else {
				return Ok(());
			};
			one.thread.apply(change.clone())
		};
		if let Err(refusal) = taken {
			// tolerant: the object keeps the part as it was, and the next
			// report that fits replaces it.
			env.store
				.log(&format!("the agent reported what its session cannot show: {refusal}"));
			continue;
		}
		within(HOSTING_DEADLINE, env.rooms.change::<Thread>(handle, &change))
			.await
			.map_err(|error| error.message)?;
	}
	Ok(())
}
