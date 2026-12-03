//! Device deletion retains its bounded plan and exact blocked browser request.
//! Session databases go first, so a refused deletion keeps bootstrap metadata.
use super::{Error, erase::Deletion, session, session::SESSION_PREFIX};
use glowcap::loam::{BrowserStorageFence, BrowserStoreLock, Store};
use std::{cell::RefCell, rc::Rc};
use wasm_bindgen::{JsCast, prelude::*};
use wasm_bindgen_futures::JsFuture;

#[wasm_bindgen]
pub struct RoomsBrowserData {
	plan: Rc<Plan>,
}
struct Plan {
	pending: RefCell<Option<Rc<Deletion>>>,
	serial: tokio::sync::Mutex<()>,
}

async fn session_ids(limit: Option<usize>) -> Result<Vec<String>, Error> {
	let factory = js_sys::Reflect::get(&js_sys::global(), &"indexedDB".into())?;
	let enumerate = js_sys::Reflect::get(&factory, &"databases".into())?
		.dyn_into::<js_sys::Function>()
		.map_err(|_| Error::Unavailable)?;
	let promise = enumerate
		.call0(&factory)?
		.dyn_into::<js_sys::Promise>()
		.map_err(|_| Error::Unavailable)?;
	let names = js_sys::Array::from(&JsFuture::from(promise).await?);
	let mut selected = Vec::new();
	for row in names.iter() {
		let Some(name) = js_sys::Reflect::get(&row, &"name".into())?.as_string() else {
			continue;
		};
		let Some(id) = name.strip_prefix(SESSION_PREFIX).filter(|id| session::valid_tab(id)) else {
			continue;
		};
		if limit.is_some_and(|limit| selected.len() >= limit) {
			return Err(Error::Platform(
				"Rooms database inventory exceeds its deletion budget".into(),
			));
		}
		selected.push(id.to_owned());
	}
	selected.sort();
	Ok(selected)
}
impl Plan {
	async fn erase(&self) -> Result<Rc<BrowserStorageFence>, Error> {
		let _serial = self.serial.lock().await;
		let pending = self.pending.borrow().clone();
		let profile = match pending.as_ref().and_then(|request| request.profile()) {
			Some(profile) => profile,
			None => Rc::new(BrowserStorageFence::exclusive(session::PROFILE_LOCK).await.map_err(|error| {
				if error.code() == glowcap::loam::WOULD_BLOCK {
					Error::Platform("Another tab is opening or deleting a workspace. Wait for it to finish, then retry Delete browser data".into())
				} else {
					Error::Platform(error.to_string())
				}
			})?),
		};
		if let Some(pending) = pending {
			self.wait(pending).await?;
		}
		let ids = session_ids(Some(session::WORKSPACE_LIMIT)).await?;
		let mut ready = Vec::with_capacity(ids.len());
		for id in ids {
			let name = format!("{SESSION_PREFIX}{id}");
			let lock = BrowserStoreLock::acquire(&name).await.map_err(|error| {
				if error.code() == glowcap::loam::WOULD_BLOCK {
					Error::Platform("Close the other tab's Rooms workspace, then retry Delete browser data".into())
				} else {
					Error::Platform(error.to_string())
				}
			})?;
			ready.push((name, lock));
		}
		for (name, lock) in ready {
			self.erase_named(&name, Some(lock), profile.clone()).await?;
		}
		self.erase_named("rooms-history", None, profile.clone()).await?;
		Ok(profile)
	}
	async fn erase_named(
		&self,
		name: &str,
		lock: Option<BrowserStoreLock>,
		profile: Rc<BrowserStorageFence>,
	) -> Result<(), Error> {
		let request = Deletion::start_named(name, lock, Some(profile))?;
		*self.pending.borrow_mut() = Some(request.clone());
		self.wait(request).await
	}
	async fn wait(&self, request: Rc<Deletion>) -> Result<(), Error> {
		let result = request.wait().await;
		if request.finished() {
			self.pending.borrow_mut().take();
		}
		result
	}
}
#[wasm_bindgen]
impl RoomsBrowserData {
	#[wasm_bindgen(constructor)]
	pub fn new() -> Self {
		Self {
			plan: Rc::new(Plan {
				pending: RefCell::default(),
				serial: tokio::sync::Mutex::new(()),
			}),
		}
	}
	/// List workspace IDs without opening their Stores or claiming their locks.
	#[wasm_bindgen(js_name = savedWorkspaces)]
	pub async fn saved_workspaces() -> Result<Vec<String>, JsValue> {
		session_ids(None)
			.await
			.map_err(|e| js_sys::Error::new(&e.to_string()).into())
	}

	/// Existing private owner keys identify workspaces after interrupted
	/// creation or deletion, and browsers that cannot enumerate databases.
	#[wasm_bindgen(js_name = savedWorkspaceOwners)]
	pub async fn saved_workspace_owners() -> Result<Vec<String>, JsValue> {
		session::saved_owners()
			.await
			.map_err(|e| js_sys::Error::new(&e.to_string()).into())
	}

	/// The workspaces some tab on this browser holds open, read from the lock
	/// each open workspace's Store holds. Listing claims nothing.
	#[wasm_bindgen(js_name = openWorkspaces)]
	pub async fn open_workspaces() -> Result<Vec<String>, JsValue> {
		let held = Store::held().await.map_err(|e| js_sys::Error::new(&e.to_string()))?;
		Ok(held
			.iter()
			.filter_map(|name| name.strip_prefix(SESSION_PREFIX))
			.filter(|id| session::valid_tab(id))
			.map(str::to_owned)
			.collect())
	}

	/// Delete workspace `id` from this browser: its Store under the lock an
	/// open takes, then the private key that opens it. A workspace a tab holds
	/// refuses as already open, with nothing deleted. A retry after any
	/// outcome finishes what is left.
	#[wasm_bindgen(js_name = deleteWorkspace)]
	pub async fn delete_workspace(
		id: js_sys::JsString,
		admitted: js_sys::Function,
		blocked: js_sys::Function,
		complete: js_sys::Function,
	) -> Result<JsValue, JsValue> {
		let id =
			crate::js_text::scalar(&id, session::TAB_LIMIT).map_err(|error| js_sys::Error::new(error.message()))?;
		if !session::valid_tab(&id) {
			return Err(js_sys::Error::new("invalid Rooms workspace identity").into());
		}
		let profile = session::profile_read()
			.await
			.map_err(|error| crate::failure::js_error(&error.into()))?;
		let lock = BrowserStoreLock::acquire(&format!("{SESSION_PREFIX}{id}"))
			.await
			.map_err(session::custody_error)
			.map_err(|error| crate::failure::js_error(&error))?;
		let retirement = session::Retirement::prepare(&id)
			.await
			.map_err(|error| crate::failure::js_error(&error.into()))?;
		admitted.call0(&JsValue::UNDEFINED)?;
		let report_failure = Rc::new(RefCell::new(None));
		let failure = report_failure.clone();
		let removed = lock
			.erase_database(
				move || {
					if let Err(error) = blocked.call0(&JsValue::UNDEFINED) {
						*failure.borrow_mut() = Some(error);
					}
				},
				async move {
					let _profile = profile;
					if let Some(retirement) = retirement {
						retirement.commit().await?;
					}
					Ok(complete.call0(&JsValue::UNDEFINED))
				},
			)
			.await
			.map_err(|error| crate::failure::js_error(&error.into()))?;
		let failure = report_failure.borrow_mut().take();
		removed.and_then(|value| failure.map_or(Ok(value), Err))
	}

	/// Erase the browser's Rooms data. `complete` clears any page preferences
	/// synchronously before another workspace may start.
	pub fn erase(&self, complete: Option<js_sys::Function>) -> js_sys::Promise {
		let plan = self.plan.clone();
		wasm_bindgen_futures::future_to_promise(async move {
			let _profile = plan.erase().await.map_err(|e| js_sys::Error::new(&e.to_string()))?;
			complete.map_or(Ok(JsValue::UNDEFINED), |finish| finish.call0(&JsValue::UNDEFINED))
		})
	}
}
impl Default for RoomsBrowserData {
	fn default() -> Self {
		Self::new()
	}
}
