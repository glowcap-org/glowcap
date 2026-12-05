//! A panicking actor-cell drop is contained: before ctx transfer the refused
//! registration carries it, and after transfer the Host failure queue does.
use super::*;

#[test]
fn panicking_actor_cell_drop_is_contained_and_diagnosed() {
	struct PanicOnDrop;
	impl Drop for PanicOnDrop {
		fn drop(&mut self) {
			panic!("actor cell destructor panic");
		}
	}

	let runtime = tokio::runtime::Builder::new_current_thread()
		.enable_all()
		.build()
		.expect("current-thread runtime");
	let local = tokio::task::LocalSet::new();
	let diagnostics = local.block_on(&runtime, async {
		let host = Host::new_host();
		host.publish("panicking-drop", move || {
			let guard = PanicOnDrop;
			Box::new(move |_verb, _args| {
				let _keep_captured = &guard;
				Ok(Argument::Void)
			})
		})
		.unwrap();
		host.close(crate::PendingWork::Cancel).await.unwrap();
		host.take_failures().unwrap()
	});

	assert!(diagnostics.iter().any(|failure| {
		failure.operation == "actor-cell.drop" && failure.primary_message == "actor cell destructor panic"
	}));
}

#[test]
fn refused_publication_attaches_panicking_actor_cell_drop() {
	struct PanicOnDrop;
	impl Drop for PanicOnDrop {
		fn drop(&mut self) {
			panic!("refused actor cell destructor panic");
		}
	}

	let host = Host::new_host();
	let guard = PanicOnDrop;
	let cell = host.shared.actor_cell(outcome_behavior(move |_verb, _args| {
		let _keep_captured = &guard;
		Ok(Argument::Void)
	}));
	let entropy = [0u8; Host::DURABLE_ENTROPY_BYTES];
	// SAFETY: `register_actor_cell` is called directly with `cell`, the fresh unregistered `ActorCell` that
	// `actor_cell` just boxed, so nothing else holds it; the closure makes the one `glowcap_host_publish_durable` call
	// on `host.shared.raw`, the live handle of the `Host` this test owns. The output buffer is null, so
	// the host refuses the call before taking ctx, and that refusal leaves the cell unregistered for
	// `register_actor_cell` to reclaim; `entropy` outlives the call, and `trampoline` and `ctx_free` are the binding's
	// callbacks for an `ActorCell`.
	let error = unsafe {
		register_actor_cell(
			cell,
			|| {
				ffi::glowcap_host_publish_durable(
					host.shared.raw.get(),
					entropy.as_ptr(),
					entropy.len(),
					trampoline,
					cell.cast(),
					ctx_free,
					std::ptr::null_mut(),
					crate::abi_constants_gen::HOST_DURABLE_SWISS_LEN,
				)
			},
			|code| code > 0,
		)
	}
	.unwrap_err();

	assert_eq!(error.code(), sys::ERR_NULL_POINTER);
	assert_eq!(error.secondary_error_count(), 1);
	assert!(
		error.secondary_errors()[0]
			.message()
			.is_some_and(|message| message.contains("refused actor cell destructor panic"))
	);
	// Rollback did not poison or consume the Host.
	host.publish("still-live", || Box::new(|_verb, _args| Ok(Argument::Void)))
		.unwrap();
}

#[test]
fn refused_publication_after_transfer_reports_panicking_actor_cell_drop() {
	struct PanicOnDrop;
	impl Drop for PanicOnDrop {
		fn drop(&mut self) {
			panic!("transferred actor cell destructor panic");
		}
	}

	let host = Host::new_host();
	let guard = PanicOnDrop;
	let cell = host.shared.actor_cell(outcome_behavior(move |_verb, _args| {
		let _keep_captured = &guard;
		Ok(Argument::Void)
	}));
	let entropy = [0u8; Host::DURABLE_ENTROPY_BYTES - 1];
	let mut swiss = [0u8; crate::abi_constants_gen::HOST_DURABLE_SWISS_LEN];
	// SAFETY: `register_actor_cell` is called directly with `cell`, the fresh unregistered `ActorCell` that
	// `actor_cell` just boxed, so nothing else holds it; the closure makes the one `glowcap_host_publish_durable` call
	// on `host.shared.raw`, the live handle of the `Host` this test owns. `entropy` is one byte short, a refusal after
	// the host took ctx, so the host runs `ctx_free` before returning and `register_actor_cell` reclaims nothing;
	// `swiss` is a local buffer that outlives the call, and `trampoline` and `ctx_free` are the binding's callbacks for
	// an `ActorCell`.
	let error = unsafe {
		register_actor_cell(
			cell,
			|| {
				ffi::glowcap_host_publish_durable(
					host.shared.raw.get(),
					entropy.as_ptr(),
					entropy.len(),
					trampoline,
					cell.cast(),
					ctx_free,
					swiss.as_mut_ptr(),
					swiss.len(),
				)
			},
			|code| code > 0,
		)
	}
	.unwrap_err();

	assert_eq!(error.code(), sys::ERR_INVALID_ARGUMENT);
	// The host freed the cell, so its drop failure is the Host's, not the refusal's.
	assert_eq!(error.secondary_error_count(), 0);
	assert!(host.take_failures().unwrap().iter().any(|failure| {
		failure.operation == "actor-cell.drop" && failure.primary_message == "transferred actor cell destructor panic"
	}));
	host.publish("still-live", || Box::new(|_verb, _args| Ok(Argument::Void)))
		.unwrap();
}
