//! One production ingress for a public directory locator or an exact access URI.
use super::*;
use rooms_application::{directory, fields::Text};
use rooms_glowcap::client::{
	Deadline,
	workspace::{DirectoryAcquisition, DirectoryImport},
};
use rooms_runtime::Error as RuntimeError;

#[wasm_bindgen]
pub struct RoomsManagedDirectoryAcquisition {
	driver: Driver,
	acquisition: Held<DirectoryAcquisition<Platform>>,
}
#[wasm_bindgen]
impl RoomsManagedDirectoryAcquisition {
	pub fn submit(&self) -> js_sys::Promise {
		let acquisition = self.acquisition.clone();
		self.driver.submit(
			0,
			move |_| async move { outcome::acquisition(acquisition.submit().await) },
		)
	}
	/// A replacement is charged while the rejected candidate remains held.
	pub fn reprepare(&self) -> js_sys::Promise {
		let acquisition = self.acquisition.clone();
		let driver = self.driver.clone();
		self.driver.submit(0, move |_| async move {
			let acquisition = acquisition.reprepare().await.map_err(RuntimeError::from)?;
			let bytes = acquisition.retained_bytes();
			let acquisition = driver.hold(acquisition, bytes)?;
			Ok(RoomsManagedDirectoryAcquisition { driver, acquisition }.into())
		})
	}
}

#[wasm_bindgen]
impl RoomsManagedWorkspace {
	/// Whether a held directory is reached through `route` already: the recipe
	/// its access capability was saved under is the one `route` yields. A
	/// directory the session does not hold is reached through nothing.
	#[wasm_bindgen(js_name = directoryRouteHeld)]
	pub fn directory_route_held(&self, id: js_sys::JsString, route: js_sys::JsString) -> js_sys::Promise {
		let local = matches!(self.home, PublicationHome::LocalOwner);
		let input = (|| {
			let id = scalar(id, 1024)?;
			let route = scalar(route, glowcap::loam::ReferenceRequest::MAX_URI_BYTES)?;
			let uri = super::super::directory_route::recipe(&route, local)?;
			Ok((
				Text::new(id.into()).ok_or_else(|| RuntimeError::invalid("Invalid directory row identity"))?,
				uri,
			))
		})();
		let (id, uri) = match input {
			Ok(input) => input,
			Err(error) => return rejected(error),
		};
		let workspace = self.workspace.clone();
		self.driver.submit(0, move |_| async move {
			let snapshot = workspace.snapshot().await.map_err(RuntimeError::from)?;
			let Some(row) = snapshot.intent.directories.as_slice().iter().find(|row| row.id == id) else {
				return Ok(JsValue::FALSE);
			};
			let held = workspace
				.custody_recipe(custody::Coordinate::new(custody::Role::DirectoryAccess, row.access))
				.await
				.map_err(RuntimeError::from)?;
			Ok(JsValue::from_bool(held.as_deref() == Some(uri.as_str())))
		})
	}
	/// Preparation fetches once and retains the complete candidate. Submission
	/// compares the saved revision. It never overwrites an intervening workspace.
	/// A held id re-routes that directory: the capability fetched through
	/// `route` replaces the held one under the same id and source.
	#[wasm_bindgen(js_name = prepareDirectory)]
	pub fn prepare_directory(
		&self,
		id: js_sys::JsString,
		route: js_sys::JsString,
		nick: js_sys::JsString,
		home: bool,
		exact: bool,
	) -> js_sys::Promise {
		let local = matches!(self.home, PublicationHome::LocalOwner);
		let input = (|| {
			let id = scalar(id, 1024)?;
			let nick = scalar(nick, 32)?;
			if !nick.is_empty() && !rooms_application::room::inbox::valid_nick(&nick) {
				return Err(RuntimeError::invalid("Invalid directory nickname"));
			}
			let route = scalar(route, glowcap::loam::ReferenceRequest::MAX_URI_BYTES)?;
			let uri = super::super::directory_route::recipe(&route, local)?;
			if uri.len() > glowcap::loam::ReferenceRequest::MAX_URI_BYTES {
				return Err(RuntimeError::invalid("Directory capability recipe is too large"));
			}
			let bytes = id.len() + nick.len() + uri.len();
			Ok((
				Text::new(id.into()).ok_or_else(|| RuntimeError::invalid("Invalid directory row identity"))?,
				Text::new(nick.into()).ok_or_else(|| RuntimeError::invalid("Invalid nickname"))?,
				uri,
				bytes,
			))
		})();
		let (id, nick, uri, bytes) = match input {
			Ok(input) => input,
			Err(error) => return rejected(error),
		};
		let workspace = self.workspace.clone();
		let driver = self.driver.clone();
		self.driver.submit(bytes, move |environment| async move {
			let dial = async {
				if local {
					environment.enliven_directory(&uri).await
				} else {
					environment.enliven(&uri).await
				}
			};
			let reference = environment
				.platform
				.within(rooms_application::room::authority::REQUEST_TIMEOUT_MS, dial)
				.await
				.ok_or_else(|| RuntimeError::from(rooms_glowcap::client::Error::Timeout("Directory acquisition")))??;
			// Fetching holds no workspace candidate. Session activity may commit
			// while it waits; select intent only after the capability is held.
			let snapshot = workspace.snapshot().await.map_err(RuntimeError::from)?;
			let held = snapshot.intent.directories.as_slice().iter().find(|row| row.id == id);
			if held.is_none() && snapshot.intent.directories.as_slice().len() == workspace::MAX_DIRECTORIES {
				return Err(RuntimeError::exhausted("Directory capacity is exhausted"));
			}
			let mut platform = environment.platform.clone();
			let source = match held {
				Some(held) => held.source,
				None => Some(key(&mut platform)?),
			};
			let row = workspace::Directory {
				id,
				access: key(&mut platform)?,
				source,
				name: None,
				inbox: None,
				home,
				nick,
				assigned_nick: None,
				nick_allocation: if exact {
					directory::registration::NicknameAllocation::Exact
				} else {
					directory::registration::NicknameAllocation::Automatic
				},
				standing: None,
			};
			let acquisition = workspace
				.prepare_directory(
					snapshot.revision,
					DirectoryImport {
						row,
						reference,
						uri: Some(uri),
					},
					&snapshot.intent,
				)
				.map_err(RuntimeError::from)?;
			let bytes = acquisition.retained_bytes();
			let acquisition = driver.hold(acquisition, bytes)?;
			Ok(RoomsManagedDirectoryAcquisition { driver, acquisition }.into())
		})
	}
}
