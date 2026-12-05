//! Receipts a revoked access left. Only the access that sent an operation can
//! read, adopt, or release its receipt, so once that access is revoked the
//! receipt can no longer change. A committed result nobody adopted would hold
//! one of the session's receipt places for good. A receipt with no result
//! changes only through its executor, which lives in memory, so one left
//! unresolved by a restart never settles and holds its place just the same. A
//! paused executor runs again only if its source resumes it, which a revoked
//! source never can, so its receipt can no longer change either. This owner
//! releases each such receipt of a revoked access, retiring a paused executor
//! with it. The release keeps the receipt, settled as released, so a
//! resubmission of its operation is answered from it and never dispatches,
//! until the replay window evicts it as it does any settled receipt. A
//! receipt whose executor runs stays until it settles or pauses, and the
//! change either makes wakes the next sweep.
//!
//! The session's change feeds start it with themselves, so every host that
//! opens a session runs it, as a sweep of the session's sweeper
//! (`sweeper.rs`). A revocation changes the grant inventory, a receipt
//! settled after its access was revoked changes content, and an executor
//! that pauses changes execution, so each wakes it. A sweep makes one private
//! read of the receipts that hold their place, and one local access
//! description per such receipt.
//!
//! A sweep skips a receipt it cannot check or release and goes on with the
//! rest. It then fails with the first it skipped, reported as `Revoked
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
pub(super) fn spawn<P: Tasks + Deadline + Clone + 'static>(
	platform: &P,
	budget: &Rc<supervision::Budget<P>>,
	writer: Rc<Writer>,
	wake: Wake,
) -> Membership<P> {
	let named = ("revoked-receipt-release", "Revoked receipt release");
	let sweeps = writer.clone();
	sweeper::spawn(platform, budget, named, writer, wake, move || {
		let writer = sweeps.clone();
		async move { sweep(&writer).await }
	})
}

/// Release every receipt that holds its place and whose source's access is
/// revoked. A paused access may resume and adopt its result or release it, so
/// its receipt stays, and so does any paused executor it holds. The release
/// verb checks no revocation itself, because a content callback cannot ask an
/// access about its state, so this read is the check. A receipt that fails is
/// skipped, and the first failure is the sweep's.
async fn sweep(writer: &Writer) -> Result<()> {
	let root = writer.root()?;
	let listed = writer.idempotent("inert-effects", &[root.clone().into()]).await?;
	let rows = listed
		.as_list()
		.ok_or_else(|| Error::invalid("invalid inert receipt list"))?;
	each(rows, |row| release_if_revoked(writer, &root, row)).await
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

async fn release_if_revoked(writer: &Writer, root: &Ref, row: &Argument) -> Result<()> {
	let Some([Argument::String(id), source]) = row.as_list() else {
		return Err(Error::invalid("invalid inert receipt row"));
	};
	let source = Ref::try_from(source).map_err(|_| Error::invalid("an inert receipt names no source"))?;
	let described = writer.host.send(&source, "describe-access", &[]).await?;
	if matches!(loam::UseDescription::read(&described)?, loam::UseDescription::Revoked) {
		let answer = writer
			.idempotent(
				"release-inert-effect",
				&[root.clone().into(), id.as_str().into(), source.into()],
			)
			.await?;
		// An executor that started after the listing keeps its receipt. Its
		// settlement or pause is a session change, which wakes the next sweep.
		answered(&answer)?;
	}
	Ok(())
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
