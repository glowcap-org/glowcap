use super::*;
use serde_json::json;
use std::time::Duration;

fn destination(seed: char) -> Scope {
	scope(seed, 'a')
}

fn scope(destination: char, grant: char) -> Scope {
	serde_json::from_value(json!({
		"kind": "direct",
		"grant": grant.to_string().repeat(64),
		"conversation": format!("direct-{destination}"),
		"target": destination.to_string().repeat(64),
	}))
	.expect("test scope decodes")
}

fn verifier(byte: u8) -> Verifier {
	Verifier::from_bytes([byte; 32])
}

fn attempt(generation: u64, ordinal: u64) -> AttemptId {
	AttemptId {
		generation: NonZeroU64::new(generation).unwrap(),
		ordinal: NonZeroU64::new(ordinal).unwrap(),
	}
}

#[test]
fn an_exact_retry_recovers_the_same_generation_on_the_committed_route() {
	let now = Instant::now();
	let first = destination('1');
	let second = destination('2');
	let mut issuer =
		Issuer::new(TurnId(9), first, verifier(1), now, now + Duration::from_secs(60)).expect("valid live issuer");
	assert_eq!(issuer.turn(), TurnId(9));
	assert_eq!(issuer.deadline(), now + Duration::from_secs(60));

	assert!(matches!(
		issuer.redeem(now, attempt(1, 1), second.clone(), verifier(9), verifier(2)),
		Redemption::Refused(Refusal::WrongPredecessor)
	));
	assert!(matches!(
		issuer.redeem(now, attempt(1, 1), second.clone(), verifier(1), verifier(2)),
		Redemption::Committed { generation, replayed: false } if generation.get() == 2
	));
	assert!(matches!(
		issuer.redeem(now, attempt(1, 1), second.clone(), verifier(1), verifier(2)),
		Redemption::Committed { generation, replayed: true } if generation.get() == 2
	));
	assert!(matches!(
		issuer.redeem(now, attempt(1, 1), destination('3'), verifier(1), verifier(2)),
		Redemption::Refused(Refusal::OperationConflict)
	));
}

#[test]
fn only_the_current_predecessor_can_replace_and_only_one_receipt_is_retained() {
	let now = Instant::now();
	let first = destination('1');
	let second = destination('2');
	let third = destination('3');
	let mut issuer = Issuer::new(
		TurnId(10),
		first.clone(),
		verifier(1),
		now,
		now + Duration::from_secs(60),
	)
	.expect("valid live issuer");

	assert!(matches!(
		issuer.redeem(now, attempt(1, 1), second.clone(), verifier(1), verifier(2)),
		Redemption::Committed { .. }
	));
	assert!(matches!(
		issuer.redeem(now, attempt(2, 1), third.clone(), verifier(2), verifier(3)),
		Redemption::Committed { generation, replayed: false } if generation.get() == 3
	));
	assert!(matches!(
		issuer.redeem(now, attempt(1, 1), second, verifier(1), verifier(2)),
		Redemption::Refused(Refusal::WrongPredecessor)
	));
	assert_eq!(issuer.close(), Some(third));
	assert_eq!(issuer.close(), None);
}

#[test]
fn verification_can_fence_until_the_hard_deadline() {
	let now = Instant::now();
	let deadline = now + Duration::from_secs(60);
	let mut issuer = Issuer::new(TurnId(11), destination('1'), verifier(1), now, deadline).expect("valid live issuer");

	assert_eq!(
		issuer.verify(
			deadline - Duration::from_nanos(1),
			attempt(1, 1),
			verifier(1),
			verifier(2)
		),
		Verification::CannotCommit(NonZeroU64::MIN)
	);
	assert_eq!(
		issuer.verify(deadline, attempt(1, 2), verifier(1), verifier(2)),
		Verification::Refused(Refusal::Closed)
	);
	assert_eq!(issuer.close(), None);
}

#[test]
fn redemption_at_the_hard_deadline_closes_the_issuer() {
	let now = Instant::now();
	let deadline = now + Duration::from_secs(60);
	let mut issuer = Issuer::new(TurnId(12), destination('1'), verifier(1), now, deadline).expect("valid live issuer");

	assert!(matches!(
		issuer.redeem(deadline, attempt(1, 1), destination('2'), verifier(1), verifier(2)),
		Redemption::Refused(Refusal::Closed)
	));
	assert_eq!(issuer.close(), None);
}

#[test]
fn invalid_lifetimes_destinations_and_verifier_reuse_are_rejected() {
	let now = Instant::now();
	assert!(Issuer::new(TurnId(13), destination('1'), verifier(1), now, now).is_none());

	let mut issuer = Issuer::new(
		TurnId(14),
		destination('1'),
		verifier(1),
		now,
		now + Duration::from_secs(60),
	)
	.expect("valid live issuer");
	assert!(matches!(
		issuer.redeem(now, attempt(1, 1), destination('1'), verifier(1), verifier(2)),
		Redemption::Refused(Refusal::SameDestination)
	));
	assert!(matches!(
		issuer.redeem(now, attempt(1, 1), destination('2'), verifier(1), verifier(1)),
		Redemption::Refused(Refusal::UnchangedVerifier)
	));
	assert!(matches!(
		issuer.redeem(now, attempt(1, 1), scope('2', 'b'), verifier(1), verifier(2)),
		Redemption::Refused(Refusal::InvalidDestination)
	));

	let invalid: Scope = serde_json::from_value(json!({
		"kind": "other",
		"grant": "1".repeat(64),
		"conversation": "invalid",
		"target": "a".repeat(64),
	}))
	.expect("invalid scope still decodes");
	assert!(
		Issuer::new(
			TurnId(15),
			invalid.clone(),
			verifier(1),
			now,
			now + Duration::from_secs(60)
		)
		.is_none()
	);
	assert!(matches!(
		issuer.redeem(now, attempt(1, 1), invalid, verifier(1), verifier(2)),
		Redemption::Refused(Refusal::InvalidDestination)
	));
}

#[test]
fn verifier_formatting_redacts_secret_bytes() {
	let secret = verifier(0x5a);
	assert_eq!(format!("{secret:?}"), "Verifier([redacted])");
}

#[test]
fn newer_fences_keep_earlier_attempts_uncommittable_until_a_new_generation() {
	let now = Instant::now();
	let target = destination('2');
	let mut issuer = Issuer::new(
		TurnId(16),
		destination('1'),
		verifier(1),
		now,
		now + Duration::from_secs(60),
	)
	.unwrap();
	let lost = attempt(1, 1);
	let second = attempt(1, 2);
	assert_eq!(
		issuer.verify(now, lost, verifier(1), verifier(2)),
		Verification::CannotCommit(NonZeroU64::MIN)
	);
	assert_eq!(
		issuer.verify(now, second, verifier(1), verifier(3)),
		Verification::CannotCommit(NonZeroU64::MIN)
	);
	assert!(matches!(
		issuer.redeem(now, lost, target.clone(), verifier(1), verifier(2)),
		Redemption::Refused(Refusal::Fenced)
	));
	assert!(matches!(
		issuer.redeem(now, second, target.clone(), verifier(1), verifier(3)),
		Redemption::Refused(Refusal::Fenced)
	));

	let committed = attempt(1, 3);
	assert!(matches!(
		issuer.redeem(now, committed, target.clone(), verifier(1), verifier(4)),
		Redemption::Committed { replayed: false, .. }
	));
	assert_eq!(
		issuer.verify(now, committed, verifier(1), verifier(4)),
		Verification::Committed(NonZeroU64::new(2).unwrap())
	);
	let next = attempt(2, 1);
	assert!(matches!(
		issuer.redeem(now, next, destination('3'), verifier(4), verifier(5)),
		Redemption::Committed { replayed: false, .. }
	));
}
