//! Each scenario owns its store, runtime and deadline.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Scenario {
	Installation,
	Standing,
	Receipts,
	Workspace,
	JoinRetry,
	Stalled,
	Revocation,
	Pending,
	UncertainJoin,
	UncertainRegistration,
	RefusedSubscription,
}

#[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
pub(in crate::session_executor) async fn standing_recovers_from_lost_updates_and_busy_seats() {
	Scenario::Standing.run().await;
}

#[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
pub(in crate::session_executor) async fn standing_retains_stalled_receipts() {
	Scenario::Receipts.run().await;
}

impl Scenario {
	/// Select the upstream fixture's optional facets and fault behavior.
	pub(super) fn options(self) -> u8 {
		match self {
			Self::Installation | Self::Standing | Self::Receipts => 0,
			Self::Workspace | Self::JoinRetry | Self::Stalled => 3,
			Self::Revocation => 20,
			Self::Pending => 5,
			Self::UncertainJoin => 6,
			Self::UncertainRegistration => 7,
			Self::RefusedSubscription => 8,
		}
	}
}

#[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
pub(in crate::session_executor) async fn installation_preserves_edits_and_retains_failed_cleanup() {
	Scenario::Installation.run().await;
}

#[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
pub(in crate::session_executor) async fn workspace_reconciles_memberships() {
	Scenario::Workspace.run().await;
}

#[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
pub(in crate::session_executor) async fn revoking_the_child_retires_the_upstream_seat() {
	Scenario::Revocation.run().await;
}

#[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
pub(in crate::session_executor) async fn pending_admission_keeps_cleanup_custody() {
	Scenario::Pending.run().await;
}

#[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
pub(in crate::session_executor) async fn uncertain_join_retries_after_delay_or_on_request() {
	Scenario::UncertainJoin.run().await;
}

#[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
pub(in crate::session_executor) async fn uncertain_registration_retries_on_request() {
	Scenario::UncertainRegistration.run().await;
}

#[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
pub(in crate::session_executor) async fn refused_subscription_retries_with_a_new_receipt() {
	Scenario::RefusedSubscription.run().await;
}

#[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
pub(in crate::session_executor) async fn retry_joins_independently() {
	Scenario::JoinRetry.run().await;
}

#[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
pub(in crate::session_executor) async fn stalled_rooms_release_request_capacity() {
	Scenario::Stalled.run().await;
}
