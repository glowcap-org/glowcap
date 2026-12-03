//! Exclusive custody of an IndexedDB name, including before a Store opens.
use super::{js_error, retained};
use crate::{
	Result,
	loam::{Limits, Schema, Store, WOULD_BLOCK, invalid},
};
use js_sys::{Array, Function, Promise};
use std::future::Future;
use wasm_bindgen::{JsCast, prelude::*};
use wasm_bindgen_futures::JsFuture;

#[wasm_bindgen(module = "/src/loam/browser/storage.js")]
extern "C" {
	#[wasm_bindgen(catch, js_name = held)]
	fn js_held() -> std::result::Result<Promise, JsValue>;
	#[wasm_bindgen(catch, js_name = claim)]
	fn js_claim(name: &str) -> std::result::Result<Promise, JsValue>;
	#[wasm_bindgen(catch, js_name = fence)]
	fn js_fence(name: &str, shared: bool) -> std::result::Result<Promise, JsValue>;
	#[wasm_bindgen(js_name = release)]
	fn js_release(held: &JsValue) -> Promise;
	#[wasm_bindgen(catch, js_name = erase)]
	fn js_erase(name: &str, blocked: &Function) -> std::result::Result<Promise, JsValue>;
}

impl Store {
	/// Names reserved by a Store open, pending startup, or deletion on this
	/// origin. This snapshot does not claim custody of any name.
	pub async fn held() -> Result<Vec<String>> {
		retained(async {
			let names = JsFuture::from(js_held().map_err(js_error)?).await.map_err(js_error)?;
			Array::from(&names)
				.iter()
				.map(|name| {
					name.as_string()
						.ok_or_else(|| invalid("browser Loam lock name is not text"))
				})
				.collect()
		})
		.await
	}
}

/// Exclusive use of one name, before opening its Store or retiring its
/// database and accompanying records. Opening transfers custody to the Store.
pub struct BrowserStoreLock {
	name: String,
	pub(super) held: Option<JsValue>,
}

/// An origin-local fence for an embedding's storage operation that can
/// span multiple databases. Its names are separate from Store custody.
pub struct BrowserStorageFence {
	_lease: BrowserStoreLock,
}

impl BrowserStorageFence {
	pub async fn shared(name: &str) -> Result<Self> {
		Self::acquire(name, true).await
	}

	pub async fn exclusive(name: &str) -> Result<Self> {
		Self::acquire(name, false).await
	}

	async fn acquire(name: &str, shared: bool) -> Result<Self> {
		let lease = BrowserStoreLock::claim(name, move |name| js_fence(name, shared)).await?;
		Ok(Self { _lease: lease })
	}
}

impl BrowserStoreLock {
	/// A name in use refuses with `WOULD_BLOCK` before any storage changes.
	pub async fn acquire(name: &str) -> Result<Self> {
		Self::claim(name, js_claim).await
	}

	async fn claim(
		name: &str,
		claim: impl FnOnce(&str) -> std::result::Result<Promise, JsValue> + 'static,
	) -> Result<Self> {
		if name.is_empty() || name.len() > 256 {
			return Err(invalid("Loam database name must contain 1 to 256 UTF-8 bytes"));
		}
		let name = name.to_owned();
		retained(async move {
			let held = JsFuture::from(claim(&name).map_err(js_error)?)
				.await
				.map_err(js_error)?;
			if held.is_null() {
				return Err(crate::Error::with_detail(
					WOULD_BLOCK,
					"Loam store is owned by another tab".into(),
				));
			}
			Ok(Self { name, held: Some(held) })
		})
		.await
	}

	/// Open under this claim. `bootstrap` permits creation under the
	/// identity the caller has already persisted.
	pub async fn open(self, identity: [u8; 16], bootstrap: bool, schemas: &[Schema], limits: Limits) -> Result<Store> {
		let name = self.name.clone();
		let mode = if bootstrap { 2 } else { 0 };
		Store::open_mode(&name, Some(self), identity, mode, schemas, limits).await
	}

	/// Delete the IndexedDB database by name, then finish the embedding's
	/// cleanup under the same lock. The caller owns the database namespace.
	/// The request removes its contents regardless of schema. A missing
	/// database succeeds and still runs the cleanup.
	pub async fn erase_database<T: 'static>(
		mut self,
		on_blocked: impl FnMut() + 'static,
		after: impl Future<Output = Result<T>> + 'static,
	) -> Result<T> {
		retained(async move {
			let result = async {
				let blocked: Closure<dyn FnMut()> = Closure::new(on_blocked);
				JsFuture::from(js_erase(&self.name, blocked.as_ref().unchecked_ref()).map_err(js_error)?)
					.await
					.map_err(js_error)?;
				drop(blocked);
				after.await
			}
			.await;
			let released = self.held.take().map(|held| JsFuture::from(js_release(&held)));
			if let Some(released) = released {
				let released = released.await.map_err(js_error);
				result.and_then(|value| released.map(|_| value))
			} else {
				result
			}
		})
		.await
	}
}
impl Drop for BrowserStoreLock {
	fn drop(&mut self) {
		if let Some(held) = self.held.take() {
			drop(js_release(&held));
		}
	}
}
