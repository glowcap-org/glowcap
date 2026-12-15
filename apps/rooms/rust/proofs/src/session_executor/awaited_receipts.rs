//! A sender inside the session learns how its command settled after a burst
//! of later commands pushed the receipt out of the replay window. A room's
//! standing change and a direct conversation's admission each still reach
//! their worker.
use super::{
	membership_standing::{applied, command},
	*,
};
use rooms_glowcap::client::workspace::{EffectStatus, Workspace};

/// The session content, with every receipt status read refused while `held`
/// is set, so a scenario chooses when the membership worker reads its own
/// receipt back. Other verbs, the effect inventory among them, pass through.
pub(super) struct HoldStatus {
	pub inner: Box<dyn Content>,
	pub held: Rc<Cell<bool>>,
}
impl Content for HoldStatus {
	fn dependent_requirement(&self, input: Invocation<'_>) -> Result<Requirement> {
		self.inner.dependent_requirement(input)
	}
	fn requirement(&self, input: Invocation<'_>) -> Result<Requirement> {
		self.inner.requirement(input)
	}
	fn references(&self, input: Invocation<'_>) -> Result<Vec<loam::ReferenceRequest>> {
		self.inner.references(input)
	}
	fn invoke(&self, call: &mut Call<'_>, input: Invocation<'_>) -> Result<Argument> {
		if input.verb == "effect-status" && self.held.get() {
			return Err(loam::refusal("the scenario holds receipt status reads"));
		}
		self.inner.invoke(call, input)
	}
}

/// The preference receipts the source's inventory lists with `status`.
async fn preferences(workspace: &Workspace<Platform>, status: EffectStatus) -> Vec<String> {
	workspace
		.effects()
		.await
		.unwrap()
		.into_iter()
		.filter(|entry| entry.operation.contains(":preference:") && entry.status == status)
		.map(|entry| entry.operation)
		.collect()
}

/// A standing change the room applied settles while status reads are held,
/// and enough local commands follow to push its receipt out of the replay
/// window. The membership worker still learns it committed, so the next
/// standing change reaches the room.
pub(super) async fn standing(host: &Host, workspace: &Workspace<Platform>, seat: &Ref, held: &Cell<bool>) {
	let earlier = preferences(workspace, EffectStatus::Committed).await;
	held.set(true);
	command(workspace, 20, "setRoomStanding", &["conversation", "held away"]).await;
	applied(host, seat, "held away").await;
	// The room has applied the change. Its receipt settles, and the worker
	// cannot read it while status reads are held.
	assert!(
		environment::within(2_000, async {
			while preferences(workspace, EffectStatus::Committed)
				.await
				.iter()
				.all(|id| earlier.contains(id))
			{
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"the applied standing change did not settle"
	);
	// Each local command reserves a receipt place, and enough of them reach
	// every receipt that may leave the replay window.
	for number in 0..custody::MAX_EFFECTS {
		let draft = format!("draft {number}");
		command(workspace, 21 + number, "setDraft", &["conversation", &draft]).await;
	}
	held.set(false);
	// The next change wakes the worker, which reads its receipt back.
	command(workspace, 30, "setDraft", &["conversation", ""]).await;
	command(workspace, 31, "setRoomStanding", &["conversation", "after eviction"]).await;
	applied(host, seat, "after eviction").await;
}

/// The operations the source's inventory lists now, taken before a worker
/// starts so its own receipt is the one that appears after.
pub(super) async fn operations(workspace: &Workspace<Platform>) -> Vec<String> {
	workspace
		.effects()
		.await
		.unwrap()
		.into_iter()
		.map(|entry| entry.operation)
		.collect()
}

/// A membership's own admission settles committed with nothing retained, and
/// enough local commands to push its receipt out of the replay window follow
/// before the worker reads it back. The worker still learns it committed and
/// becomes ready. Status reads start held, `earlier` lists the operations
/// from before the worker started, and `conversation` takes the drafts.
pub(super) async fn admission(
	workspace: &Workspace<Platform>,
	membership: &managed::Membership<Platform>,
	held: &Cell<bool>,
	earlier: &[String],
	conversation: &str,
) {
	assert!(held.get(), "the worker must not read its admission before the burst");
	assert!(
		environment::within(2_000, async {
			while !workspace
				.effects()
				.await
				.unwrap()
				.iter()
				.any(|entry| entry.status == EffectStatus::Committed && !earlier.contains(&entry.operation))
			{
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"the admission did not settle"
	);
	for number in 0..custody::MAX_EFFECTS {
		let draft = format!("draft {number}");
		command(workspace, 40 + number, "setDraft", &[conversation, &draft]).await;
	}
	held.set(false);
	// The next change wakes the worker, which reads its admission back.
	command(workspace, 40 + custody::MAX_EFFECTS, "setDraft", &[conversation, ""]).await;
	assert!(
		environment::within(2_000, async {
			while !matches!(membership.status(), Some(Ok(()))) {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"the membership is not ready: {:?}",
		membership.status()
	);
}
