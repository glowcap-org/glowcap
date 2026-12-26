//! A busy loop still gives the executor's other tasks their turns.

use super::*;
use std::cell::Cell;
use std::time::Duration;

/// Far more deliveries than one pass of the loop runs, so a timer that fires
/// before the last one interrupted the storm.
const STORM_DELIVERIES: u32 = 100_000;

/// An actor that tells itself on every delivery keeps every zero-timeout
/// step productive. The loop's stepping pass must still return to the
/// executor, so a timer on the same thread fires while the storm runs.
#[tokio::test]
async fn a_loop_that_never_goes_idle_yields_to_other_local_tasks() {
	tokio::task::LocalSet::new()
		.run_until(async {
			let lp = LoopShared::open(sys::DRIVER_DEFAULT_HANDSHAKE_MS, sys::DRIVER_DEFAULT_SETTLE_MS).unwrap();
			let host = crate::host::Host::from_shared(lp.wrapper_host().unwrap());
			let delivered = Rc::new(Cell::new(0));
			let own = Rc::new(RefCell::new(None::<crate::Ref>));
			let (in_turn, target, count) = (host.clone(), own.clone(), delivered.clone());
			let actor = host
				.spawn(move |_, _| {
					count.set(count.get() + 1);
					if count.get() < STORM_DELIVERIES
						&& let Some(target) = target.borrow().as_ref()
					{
						in_turn.tell(target, "again", &[]).map_err(|e| e.to_string())?;
					}
					Ok(crate::Argument::Void)
				})
				.unwrap();
			*own.borrow_mut() = Some(actor.clone());

			host.tell(&actor, "again", &[]).unwrap();
			tokio::time::sleep(Duration::from_millis(1)).await;
			let at_the_timer = delivered.get();
			// Taking the actor's own reference ends the storm.
			own.borrow_mut().take();
			assert!(
				(1..STORM_DELIVERIES).contains(&at_the_timer),
				"the timer waited for the loop to go idle, after {at_the_timer} deliveries"
			);

			drop(actor);
			lp.close();
			while !lp.released.get() {
				tokio::task::yield_now().await;
			}
		})
		.await;
}
