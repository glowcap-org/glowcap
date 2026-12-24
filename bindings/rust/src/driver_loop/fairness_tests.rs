//! A busy loop still gives the executor's other tasks their turns.

use super::*;
use std::cell::Cell;
use std::time::{Duration, Instant};

/// An actor that tells itself on every delivery keeps every zero-timeout
/// step productive. The loop's stepping pass must still return to the
/// executor, so a timer on the same thread fires while the storm runs.
#[tokio::test]
async fn a_loop_that_never_goes_idle_yields_to_other_local_tasks() {
	tokio::task::LocalSet::new()
		.run_until(async {
			let lp = LoopShared::open(sys::DRIVER_DEFAULT_HANDSHAKE_MS, sys::DRIVER_DEFAULT_SETTLE_MS).unwrap();
			let host = crate::host::Host::from_shared(lp.wrapper_host().unwrap());
			let storm_ends = Instant::now() + Duration::from_secs(2);
			let own = Rc::new(RefCell::new(None::<crate::Ref>));
			let (in_turn, target) = (host.clone(), own.clone());
			let actor = host
				.spawn(move |_, _| {
					if Instant::now() < storm_ends
						&& let Some(target) = target.borrow().as_ref()
					{
						in_turn.tell(target, "again", &[]).map_err(|e| e.to_string())?;
					}
					Ok(crate::Argument::Void)
				})
				.unwrap();
			*own.borrow_mut() = Some(actor.clone());

			let fired = Rc::new(Cell::new(None::<Instant>));
			let observed = fired.clone();
			let timer = tokio::task::spawn_local(async move {
				tokio::time::sleep(Duration::from_millis(50)).await;
				observed.set(Some(Instant::now()));
			});
			host.tell(&actor, "again", &[]).unwrap();
			timer.await.unwrap();
			let fired = fired.get().expect("the timer task ran");
			assert!(fired < storm_ends, "the timer waited for the loop to go idle");

			own.borrow_mut().take();
			drop(actor);
			lp.close();
			while !lp.released.get() {
				tokio::task::yield_now().await;
			}
		})
		.await;
}
