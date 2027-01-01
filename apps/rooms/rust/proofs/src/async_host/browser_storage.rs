//! Real IndexedDB ownership under Chromium.
mod records;
use rooms_browser::{
	platform::Platform,
	storage::{Database, Error},
};
use wasm_bindgen::prelude::*;
#[wasm_bindgen]
pub async fn rooms_browser_storage_contract() -> String {
	super::install_panic_hook();
	let left = Database::open().await.unwrap();
	let right = Database::open().await.unwrap();
	let mut first = Platform::new().unwrap();
	let mut second = first.clone();
	let (a, b) = tokio::join!(left.source(&mut first), right.source(&mut second));
	let source = a.unwrap();
	assert_eq!(source, b.unwrap());
	left.close().await;
	assert!(left.is_closed());
	assert_eq!(left.source(&mut first).await, Err(Error::Closed));
	assert!(!right.is_closed());
	assert_eq!(right.source(&mut second).await.unwrap(), source);
	right.close().await;
	let reopened = Database::open().await.unwrap();
	assert_eq!(reopened.source(&mut first).await.unwrap(), source);
	reopened.close().await;
	source.as_str().unwrap().into()
}
