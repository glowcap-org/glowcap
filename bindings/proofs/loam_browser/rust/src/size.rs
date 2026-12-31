//! A browser Store holds itself to the origin's quota and to the capacity
//! its application sets, and refuses an add before the database does.
use super::*;
use wasm_bindgen_futures::JsFuture;

const SIZED: &str = "glowcap-loam-size-proof";

#[wasm_bindgen]
pub async fn size(pause_estimate: js_sys::Function, resume: js_sys::Function) -> Result<(), JsValue> {
	// The first metadata put throws synchronously. The quota refusal
	// must survive the callback error and release the claim for retry.
	assert!(
		Store::open(SIZED, [8; 16], true, &[SCHEMA], Limits::default())
			.await
			.is_err_and(|error| error.code() == glowcap::loam::FULL)
	);
	let mut store = Store::open(SIZED, [8; 16], true, &[SCHEMA], Limits::default())
		.await
		.map_err(message)?;
	let opened = store
		.size()
		.map_err(message)?
		.expect("the origin's quota limits a new Store");
	assert!(!opened.adds_refused(), "a new Store has room under the origin's quota");
	store
		.create_resource(&policy(), SCHEMA, 1, b"kept", 2)
		.await
		.map_err(message)?;
	let held = store.size().map_err(message)?.expect("the limit stays");
	assert!(held.used > opened.used, "a commit counts the bytes it put");

	// A capacity below what the Store holds is taken, and adds are refused.
	let least = store.least_capacity().map_err(message)?;
	assert!(least > 0);
	assert!(store.resize(least - 1).is_err());
	assert_eq!(store.size().map_err(message)?, Some(held));
	store.resize(least).map_err(message)?;
	let full = store.size().map_err(message)?.expect("the capacity is the limit");
	assert_eq!(full.limit, least as u64);
	assert!(full.adds_refused());
	let Err(refusal) = store.create_resource(&policy(), SCHEMA, 1, b"refused", 2).await else {
		panic!("a full Store accepted a creation");
	};
	assert_eq!(refusal.code(), UNCHANGED);
	assert!(
		refusal
			.secondary_errors()
			.iter()
			.any(|error| error.code() == glowcap::loam::FULL)
	);
	// The last-error slot belongs to the next operation. Recovery
	// must still report the cause of this particular rollback.
	assert!(store.resize(least - 1).is_err());
	assert!(store.recover_creation().await.is_err_and(|error| error == refusal));
	let refused = store.size().map_err(message)?.expect("the capacity is the limit");
	assert_eq!(refused.writes_refused, 1);
	assert!(
		refused.adds_refused(),
		"measuring the origin again leaves a full Store full"
	);

	// Room given back admits the same creation.
	store.resize(1 << 30).map_err(message)?;
	store
		.create_resource(&policy(), SCHEMA, 1, b"admitted", 2)
		.await
		.map_err(message)?;
	// A collection still owns the store after its observer goes away.
	// Closing must join it, including the quota check at the limit.
	store
		.resize(store.least_capacity().map_err(message)?)
		.map_err(message)?;
	let measuring = pause_estimate
		.call0(&JsValue::UNDEFINED)?
		.dyn_into::<js_sys::Promise>()?;
	let mut step = Box::pin(store.collect(1));
	assert!(step.as_mut().poll(&mut Context::from_waker(Waker::noop())).is_pending());
	JsFuture::from(measuring).await?;
	drop(step);
	// IndexedDB is idle now, but the estimate still needs the Store.
	let mut close = Box::pin(store.close());
	assert!(
		close
			.as_mut()
			.poll(&mut Context::from_waker(Waker::noop()))
			.is_pending()
	);
	drop(close);
	JsFuture::from(js_sys::Promise::resolve(&JsValue::UNDEFINED)).await?;
	store.record_bytes().map_err(message)?;
	resume.call0(&JsValue::UNDEFINED)?;
	store.close().await.map_err(message)?;
	assert_eq!(store.collect(1).await.unwrap_err(), store.record_bytes().unwrap_err());
	Ok(())
}
