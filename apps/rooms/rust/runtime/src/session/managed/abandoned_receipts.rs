//! Receipts their sender abandoned: one a revoked access left, and one a
//! membership worker sent before it ended.
//!
//! Only the access that sent an operation can read, adopt, or release its
//! receipt, so once that access is revoked the receipt can no longer change.
//! A membership worker sends its joins and its standing and profile changes
//! under its own operations, which no later worker names, so once it ends
//! its receipts can no longer change either. A worker is ended when this
//! session's membership budget no longer holds it. Only one session holds a
//! store at a time: a disk store holds Loam's owner lock (`flock`) for its
//! whole open lifetime, and a browser store holds its Web Lock
//! (`BrowserStoreLock`), so a second tab is refused with
//! `workspace-already-open`. No other live session can own a membership
//! receipt this sweep finds.
//!
//! A committed result nobody adopted would hold one of the session's receipt
//! places for good. A receipt with no result changes only through its
//! executor, which lives in memory, so one left unresolved by a restart never
//! settles and holds its place just the same. A paused executor runs again
//! only if its source resumes it, which a revoked source never can. This
//! owner releases each such receipt of a revoked access or an ended
//! membership worker, retiring a paused executor with it. The release keeps
//! the receipt, settled as released, so a resubmission of its operation is
//! answered from it and never dispatches, until the replay window evicts it
//! as it does any settled receipt. A receipt whose executor runs stays until
//! it settles or pauses, and the change either makes wakes the next sweep.
//!
//! A session that closed with a membership change paused leaves its receipt
//! so. Background membership changes take a place only after the next
//! session's first sweep has run or its bound has passed
//! (`supervision/places.rs`), so that sweep gives those places back before
//! background work could be refused for want of one. An ended worker's
//! receipt stays charged to the membership places until it is released.
//!
//! The session's change feeds start the owner with themselves, so every host
//! that opens a session runs it, as a sweep of the session's sweeper
//! (`sweeper.rs`). A revocation changes the grant inventory, a receipt
//! settled after its access was revoked changes content, and an executor
//! that pauses changes execution, so each wakes it. A sweep makes one private
//! read of the receipts that hold their place, and one local access
//! description per such receipt that no ended membership sent.
//!
//! A sweep skips a receipt it cannot check or release and goes on with the
//! rest. It then fails with the first it skipped, reported as `Abandoned
//! receipt release`.
//!
//! `Session::close` closes this owner before anything else it closes, so no
//! sweep runs while the session shuts down.
use super::{Membership, changes::Wake, executor::Writer, supervision, sweeper};
use crate::Error;
use glowcap::{Argument, Ref, loam};
use rooms_application::content::session::effects::Release;
use rooms_glowcap::client::{Deadline, Tasks};
use std::rc::Rc;

type Result<T> = core::result::Result<T, Error>;

/// Start the owner in the feeds' own budget, which closes it with them.
/// `memberships` holds the live membership workers, and `places` their
/// places, which open once the first sweep has run.
pub(super) fn spawn<P: Tasks + Deadline + Clone + 'static>(
	platform: &P,
	budget: &Rc<supervision::Budget<P>>,
	(memberships, places): (Rc<supervision::Budget<P>>, Rc<supervision::Places>),
	writer: Rc<Writer>,
	wake: Wake,
) -> Membership<P> {
	let named = ("abandoned-receipt-release", "Abandoned receipt release");
	let sweeps = writer.clone();
	let timer = platform.clone();
	sweeper::spawn(platform, budget, named, writer, wake, move || {
		let writer = sweeps.clone();
		let memberships = memberships.clone();
		let places = places.clone();
		let timer = timer.clone();
		async move {
			places
				.sweep(&timer, sweep(&writer, &places, |worker| memberships.contains(worker)))
				.await
		}
	})
}

/// Release every receipt that holds its place and was sent by a membership
/// worker `live` no longer names, or whose source's access is revoked. A
/// paused access may resume and adopt its result or release it, so its
/// receipt stays, and so does any paused executor it holds. The release verb
/// checks no revocation itself, because a content callback cannot ask an
/// access about its state, so this read is the check. A receipt that fails is
/// skipped, and the first failure is the sweep's. An ended membership's
/// receipt that stays is charged to `places` until a later sweep releases it
/// or lists it no more.
async fn sweep(writer: &Writer, places: &Rc<supervision::Places>, live: impl Fn(&str) -> bool) -> Result<()> {
	let root = writer.root()?;
	let charged = places.charged();
	let listed = writer.idempotent("inert-effects", &[root.clone().into()]).await?;
	let rows = listed
		.as_list()
		.ok_or_else(|| Error::invalid("invalid inert receipt list"))?;
	places.vanished(&charged, |operation| {
		rows.iter()
			.any(|row| matches!(row.as_list(), Some([Argument::String(id), _]) if id == operation))
	});
	each(rows, |row| release_if_abandoned(writer, &root, row, places, &live)).await
}

/// Whether operation `id` is one a membership worker sent that `live` no
/// longer names.
fn ended_membership(id: &str, live: impl Fn(&str) -> bool) -> bool {
	let worker = id.split_once(':').map_or(id, |(worker, _)| worker);
	worker.starts_with(supervision::MEMBERSHIP_OPERATION) && !live(worker)
}

/// Run `release` on every row, past any that fail, and return the first
/// failure.
async fn each<'a, F: Future<Output = Result<()>>>(
	rows: &'a [Argument],
	release: impl Fn(&'a Argument) -> F,
) -> Result<()> {
	let mut failed = None;
	for row in rows {
		if let Err(error) = release(row).await {
			failed.get_or_insert(error);
		}
	}
	failed.map_or(Ok(()), Err)
}

async fn release_if_abandoned(
	writer: &Writer,
	root: &Ref,
	row: &Argument,
	places: &Rc<supervision::Places>,
	live: impl Fn(&str) -> bool,
) -> Result<()> {
	let Some([Argument::String(id), source]) = row.as_list() else {
		return Err(Error::invalid("invalid inert receipt row"));
	};
	let source = Ref::try_from(source).map_err(|_| Error::invalid("an inert receipt names no source"))?;
	if ended_membership(id, live) {
		let released = release(writer, root, id, source).await;
		if matches!(released, Ok(Release::Released)) {
			places.released(id);
		} else {
			places.keep(id);
		}
		return released.map(drop);
	}
	let described = writer.host.send(&source, "describe-access", &[]).await?;
	if matches!(loam::UseDescription::read(&described)?, loam::UseDescription::Revoked) {
		release(writer, root, id, source).await?;
	}
	Ok(())
}

/// Release receipt `id` of `source`. An executor that started after the
/// listing keeps its receipt, and its settlement or pause is a session
/// change, which wakes the next sweep.
async fn release(writer: &Writer, root: &Ref, id: &str, source: Ref) -> Result<Release> {
	let answer = writer
		.idempotent("release-inert-effect", &[root.clone().into(), id.into(), source.into()])
		.await?;
	answered(&answer)
}

/// The outcome a `release-inert-effect` answer names. Any other answer is an
/// invalid one, never a release.
fn answered(answer: &Argument) -> Result<Release> {
	answer
		.as_str()
		.and_then(Release::from_wire)
		.ok_or_else(|| Error::invalid("invalid inert receipt release answer"))
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn only_an_ended_membership_workers_operations_are_its_own_to_release() {
		let live = |worker: &str| worker == "membership-live";
		assert!(ended_membership("membership-ended", live));
		assert!(ended_membership("membership-ended:3", live));
		assert!(ended_membership("membership-ended:preference:2", live));
		assert!(!ended_membership("membership-live:preference:2", live));
		assert!(!ended_membership("membership-live", live));
		assert!(
			!ended_membership("say-1", live),
			"a person's request is theirs to release"
		);
	}

	#[test]
	fn a_release_answer_is_one_of_its_words_and_any_other_is_invalid() {
		assert_eq!(answered(&"released".into()).unwrap(), Release::Released);
		assert_eq!(answered(&"running".into()).unwrap(), Release::Running);
		assert_eq!(answered(&"kept".into()).unwrap(), Release::Kept);
		assert!(answered(&"paused".into()).is_err());
		assert!(answered(&"done".into()).is_err());
		assert!(answered(&Argument::Void).is_err());
	}
	use std::cell::RefCell;

	#[tokio::test]
	async fn a_sweep_goes_past_every_row_that_fails_and_keeps_the_first_failure() {
		let rows = ["a", "b", "c"].map(|row| Argument::String(row.into()));
		let seen = RefCell::new(Vec::new());
		let swept = each(&rows, |row| {
			let Argument::String(row) = row else { unreachable!() };
			seen.borrow_mut().push(row.clone());
			let failed = row != "b";
			let row = row.clone();
			async move { if failed { Err(Error::invalid(row)) } else { Ok(()) } }
		})
		.await;
		assert_eq!(*seen.borrow(), ["a", "b", "c"]);
		assert_eq!(swept.unwrap_err().to_string(), Error::invalid("a").to_string());
	}
}
