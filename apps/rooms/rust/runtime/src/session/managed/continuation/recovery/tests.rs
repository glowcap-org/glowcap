use super::*;
use crate::entropy::EntropyUnavailable;

const FIRST: NonZeroU64 = NonZeroU64::MIN;
const SECOND: NonZeroU64 = FIRST.saturating_add(1);

fn watch() -> Watch {
	Watch::new("ocapn://example.test/s/one".into()).unwrap()
}

fn reply(settlement: Settlement, watch: Option<Watch>) -> ContinuationReply {
	ContinuationReply { settlement, watch }
}

#[test]
fn verification_can_rotate_or_fence_only_the_staged_generation() {
	assert!(matches!(
		verified(reply(Settlement::Accepted(SECOND), None), FIRST).unwrap(),
		Some(Outcome::Accepted { generation, watch: None }) if generation == SECOND
	));
	assert!(matches!(
		verified(reply(Settlement::CannotCommit(FIRST), None), FIRST).unwrap(),
		Some(Outcome::CannotCommit(generation)) if generation == FIRST
	));
	for invalid in [
		reply(Settlement::Accepted(FIRST), None),
		reply(Settlement::CannotCommit(SECOND), None),
		reply(Settlement::Accepted(SECOND), Some(watch())),
	] {
		assert!(matches!(verified(invalid, FIRST), Err(Error::Uncertain(_))));
	}
	assert!(verified(reply(Settlement::Retired, None), FIRST).unwrap().is_none());
}

#[test]
fn redemption_needs_both_the_successor_generation_and_its_watch() {
	let retained = watch();
	let (generation, published) = redeemed(reply(Settlement::Accepted(SECOND), Some(retained.clone())), FIRST)
		.unwrap()
		.unwrap();
	assert_eq!(generation, SECOND);
	assert!(published == retained);
	for invalid in [
		reply(Settlement::Accepted(SECOND), None),
		reply(Settlement::Accepted(FIRST), Some(watch())),
		reply(Settlement::CannotCommit(FIRST), None),
	] {
		assert!(matches!(redeemed(invalid, FIRST), Err(Error::Uncertain(_))));
	}
	assert!(redeemed(reply(Settlement::Retired, None), FIRST).unwrap().is_none());
}

#[test]
fn successor_requires_fresh_nonzero_platform_entropy() {
	struct Source(u8);
	impl Entropy for Source {
		fn fill(&mut self, bytes: &mut [u8]) -> Result<(), EntropyUnavailable> {
			bytes.fill(self.0);
			Ok(())
		}
	}
	let predecessor = Secret::new([1; 32]).unwrap();
	assert!(successor(&mut Source(0), &predecessor).is_err());
	assert!(successor(&mut Source(1), &predecessor).is_err());
	assert_eq!(successor(&mut Source(2), &predecessor).unwrap().bytes(), &[2; 32]);
}
