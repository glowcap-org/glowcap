//! A Store's origin lists the Stores some context holds and deletes one that
//! none holds, under the lock an open takes.
use super::*;
use glowcap::loam::BrowserStoreLock;

const DELETED: &str = "glowcap-loam-deletion-proof";

#[wasm_bindgen]
pub async fn deletion() -> Result<(), JsValue> {
	let mut store = Store::open(DELETED, [5; 16], true, &[SCHEMA], Limits::default())
		.await
		.map_err(message)?;
	assert!(
		Store::held().await.map_err(message)?.iter().any(|name| name == DELETED),
		"an open Store is held"
	);
	let refused = BrowserStoreLock::acquire(DELETED)
		.await
		.err()
		.expect("a held Store refuses deletion");
	assert_eq!(
		refused.code(),
		glowcap::loam::WOULD_BLOCK,
		"a held Store refuses as owned elsewhere"
	);
	store.close().await.map_err(message)?;
	assert!(
		!Store::held().await.map_err(message)?.iter().any(|name| name == DELETED),
		"a closed Store is released"
	);
	// The refusal kept every record: the Store reopens as it was.
	let mut store = Store::open(DELETED, [5; 16], false, &[SCHEMA], Limits::default())
		.await
		.map_err(message)?;
	store.close().await.map_err(message)?;
	BrowserStoreLock::acquire(DELETED)
		.await
		.map_err(message)?
		.erase_database(|| {}, async {
			let refused = BrowserStoreLock::acquire(DELETED)
				.await
				.err()
				.expect("metadata cleanup holds custody");
			assert_eq!(refused.code(), glowcap::loam::WOULD_BLOCK);
			Ok(())
		})
		.await
		.map_err(message)?;
	assert!(
		Store::open(DELETED, [5; 16], false, &[SCHEMA], Limits::default())
			.await
			.is_err(),
		"a deleted Store is gone, and reopening without create refuses"
	);
	BrowserStoreLock::acquire(DELETED)
		.await
		.map_err(message)?
		.erase_database(|| {}, async { Ok(()) })
		.await
		.map_err(message)?;
	Ok(())
}
