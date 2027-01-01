//! Directory metadata stays descriptive. Held readers own exact admission.
use super::*;
use rooms_glowcap::client::workspace::DirectoryReader;
use rooms_runtime::Error as RuntimeError;

#[wasm_bindgen]
impl RoomsManagedWorkspace {
	#[wasm_bindgen(js_name = resynchronizeDiscovery)]
	pub fn resynchronize_discovery(&self) -> js_sys::Promise {
		let workspace = self.workspace.clone();
		self.driver.submit(0, move |_| async move {
			workspace.resynchronize_discovery().await.map_err(RuntimeError::from)?;
			Ok(JsValue::UNDEFINED)
		})
	}
	#[wasm_bindgen(js_name = preparePublicRoom)]
	pub fn prepare_public_room(&self, expected: js_sys::JsString, selection: js_sys::JsString) -> js_sys::Promise {
		let input = (|| {
			let expected = revision(&scalar(expected, 20)?)?;
			let selection = scalar(selection, 8192)?;
			let bytes = selection.len();
			let selection: rooms_glowcap::client::workspace::PublicRoomImport =
				serde_json::from_str(&selection).map_err(|_| RuntimeError::invalid("Invalid public room selection"))?;
			Ok((expected, selection, bytes))
		})();
		let (expected, selection, bytes) = match input {
			Ok(input) => input,
			Err(error) => return rejected(error),
		};
		let workspace = self.workspace.clone();
		let driver = self.driver.clone();
		self.driver.submit(bytes, move |_| async move {
			let acquisition = match workspace.prepare_public_room(expected, selection).await {
				Ok(acquisition) => acquisition,
				Err(rooms_glowcap::client::Error::WorkspaceConflict) => return Ok(JsValue::NULL),
				Err(error) => return Err(error.into()),
			};
			let bytes = acquisition.retained_bytes();
			let acquisition = driver.hold(acquisition, bytes)?;
			Ok(RoomsManagedAcquisition { driver, acquisition }.into())
		})
	}
	/// The conversation already in the room `publication` lists, or undefined.
	#[wasm_bindgen(js_name = standingInListed)]
	pub fn standing_in_listed(&self, directory: js_sys::JsString, publication: js_sys::JsString) -> js_sys::Promise {
		let (directory, publication) = match scalar(directory, 1024).and_then(|id| Ok((id, scalar(publication, 128)?)))
		{
			Ok(input) => input,
			Err(error) => return rejected(error),
		};
		let workspace = self.workspace.clone();
		self.driver
			.submit(directory.len() + publication.len(), move |_| async move {
				let standing = workspace
					.standing_in_listed(&directory, &publication)
					.await
					.map_err(RuntimeError::from)?;
				Ok(standing
					.as_ref()
					.and_then(|id| id.text().as_str())
					.map_or(JsValue::UNDEFINED, Into::into))
			})
	}
	#[wasm_bindgen(js_name = directoryReader)]
	pub fn directory_reader(&self, id: js_sys::JsString) -> js_sys::Promise {
		let id = match scalar(id, 1024) {
			Ok(id) => id,
			Err(error) => return rejected(error),
		};
		let workspace = self.workspace.clone();
		let driver = self.driver.clone();
		self.driver.submit(id.len(), move |_| async move {
			let reader = workspace.directory_reader(&id).await.map_err(RuntimeError::from)?;
			let reader = driver.hold(reader, size_of::<DirectoryReader<Platform>>())?;
			Ok(RoomsManagedDirectoryReader { driver, reader }.into())
		})
	}
}
#[wasm_bindgen]
pub struct RoomsManagedDirectoryReader {
	driver: Driver,
	reader: Held<DirectoryReader<Platform>>,
}
#[wasm_bindgen]
impl RoomsManagedDirectoryReader {
	#[wasm_bindgen(js_name = namedRooms)]
	pub fn named_rooms(&self, name: js_sys::JsString) -> js_sys::Promise {
		let name = match scalar(name, 32) {
			Ok(name) => name,
			Err(error) => return rejected(error),
		};
		let reader = self.reader.clone();
		self.driver.submit(name.len(), move |_| async move {
			let rooms = reader.named_rooms(&name).await.map_err(RuntimeError::from)?;
			json(&serde_json::to_string(&rooms).map_err(|_| RuntimeError::invalid("Invalid directory projection"))?)
		})
	}
	/// One page of live rooms as `{ rooms, next }`. Pass nothing for the
	/// first page and `next` for the one after it.
	pub fn list(&self, cursor: Option<String>) -> js_sys::Promise {
		let after = match cursor {
			None => None,
			Some(text) => match rooms_application::directory::Cursor::parse(&text) {
				Some(cursor) => Some(cursor),
				None => return rejected(RuntimeError::invalid("Invalid directory page cursor")),
			},
		};
		let reader = self.reader.clone();
		self.driver.submit(0, move |_| async move {
			let page = reader.list(after.as_ref()).await.map_err(RuntimeError::from)?;
			json(&serde_json::to_string(&page).map_err(|_| RuntimeError::invalid("Invalid directory projection"))?)
		})
	}
	#[wasm_bindgen(js_name = advertisedLocation)]
	pub fn advertised_location(&self) -> js_sys::Promise {
		let reader = self.reader.clone();
		self.driver.submit(0, move |_| async move {
			reader
				.advertised_location()
				.await
				.map(Into::into)
				.map_err(RuntimeError::from)
		})
	}
	#[wasm_bindgen(js_name = memberRegistration)]
	pub fn member_registration(&self, peer: js_sys::JsString) -> js_sys::Promise {
		let peer = match scalar(peer, 32) {
			Ok(peer) => peer,
			Err(error) => return rejected(error),
		};
		let reader = self.reader.clone();
		self.driver.submit(peer.len(), move |_| async move {
			reader
				.member_registration(&peer)
				.await
				.map(|id| id.as_str().into())
				.map_err(RuntimeError::from)
		})
	}
}
