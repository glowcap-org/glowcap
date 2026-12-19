//! Termination and bounded diagnostics for a recorded harness process.
use crate::bot::group::Group;
use std::time::Duration;
use tokio::{process::Child, task::JoinHandle, time::timeout};

/// How long the stderr reader may take to finish after the harness exits.
const STDERR_GRACE: Duration = Duration::from_secs(2);

/// What ends with the invocation: the process, its group, and the stderr tail.
pub(super) struct Watched {
	// The group must be signalled before dropping the child can reap it.
	pub(super) group: Group,
	pub(super) child: Child,
	pub(super) tail: JoinHandle<String>,
}

impl Drop for Watched {
	fn drop(&mut self) {
		self.group.abandon(&mut self.child);
	}
}

/// End the harness's group, reap it, and take its stderr tail. The exit code
/// counts only when the harness `exited` of its own accord, since the group's
/// end is what stopped it otherwise. What went wrong goes to `note`.
pub(super) async fn reap(
	watched: &mut Watched,
	changes: &mut tokio::signal::unix::Signal,
	exited: bool,
	note: &mut (dyn FnMut(&str) + Send),
) -> (Option<i32>, String) {
	let Watched { child, group, tail } = watched;
	// Every group signal precedes reaping. Darwin can reap an exited
	// leader during stop to confirm that the refused group has disappeared.
	let code = match group.stop(child, changes).await {
		Ok(()) => {
			let code = match child.wait().await {
				Ok(status) if exited => status.code(),
				Ok(_) => None,
				Err(error) => {
					note(&format!("waiting for the harness failed: {error}"));
					None
				}
			};
			if let Err(error) = group.end() {
				note(&format!("the harness group record could not be removed: {error}"));
			}
			code
		}
		Err(error) => {
			// The leader may still run if signalling failed. Waiting here
			// would make even a cancelled turn wait for the harness.
			note(&format!("the harness group could not be ended: {error}"));
			// Darwin may already have reaped an exited harness to check for
			// surviving group members. Only read its cached status here.
			if child.id().is_none() && exited {
				child.try_wait().ok().flatten().and_then(|status| status.code())
			} else {
				None
			}
		}
	};
	let tail = match timeout(STDERR_GRACE, &mut *tail).await {
		Ok(Ok(text)) => text,
		Ok(Err(error)) => {
			note(&format!("reading the harness's error output failed: {error}"));
			String::new()
		}
		Err(_) => {
			// tolerant: a process the harness left behind may hold its error
			// output open, so after the grace the line goes without the tail.
			tail.abort();
			String::new()
		}
	};
	(code, tail)
}
