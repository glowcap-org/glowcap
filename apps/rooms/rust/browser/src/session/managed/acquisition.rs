//! Production ingress and result selection retain their complete transaction.
//! The page supplies intent. Shared admission owns custody and revision checks.
use super::*;
use rooms_glowcap::client::{
	Deadline,
	workspace::{ResultAcquisition, ResultImport},
};
use rooms_runtime::Error as RuntimeError;
use workspace::ImportRecipe as Incoming;
pub(super) fn candidate(
	expected: js_sys::JsString,
	releases: js_sys::JsString,
	intent: js_sys::JsString,
) -> Result<(u64, Vec<custody::Coordinate>, workspace::Intent)> {
	let expected = revision(&scalar(expected, 20)?)?;
	let releases = scalar(releases, 16384)?;
	let releases: Vec<custody::Coordinate> =
		serde_json::from_str(&releases).map_err(|_| RuntimeError::invalid("Invalid custody releases"))?;
	if releases.len() > rooms_application::content::session::records::FIELDS_PER_PAGE {
		return Err(RuntimeError::invalid("Custody releases exceed one page"));
	}
	let intent = scalar(intent, custody::MAX_AUTHORITY_BYTES)?;
	let intent = workspace::Intent::decode(&intent).map_err(|_| RuntimeError::invalid("Invalid workspace intent"))?;
	Ok((expected, releases, intent))
}
#[wasm_bindgen]
impl RoomsManagedWorkspace {
	#[wasm_bindgen(js_name = preparePresentationImport)]
	pub fn prepare_presentation_import(&self, raw: js_sys::JsString) -> js_sys::Promise {
		let input = scalar(raw, custody::MAX_AUTHORITY_BYTES)
			.and_then(|raw| workspace::PresentationImport::decode(&raw).map_err(RuntimeError::invalid));
		let input = match input {
			Ok(input) => input,
			Err(error) => return rejected(error),
		};
		let workspace = self.workspace.clone();
		let driver = self.driver.clone();
		self.driver.submit(custody::MAX_AUTHORITY_BYTES, move |_| async move {
			let snapshot = workspace.snapshot().await.map_err(RuntimeError::from)?;
			let intent = input.apply(&snapshot.intent).map_err(RuntimeError::invalid)?;
			let request = workspace
				.prepare_acquisition(snapshot.revision, Vec::new(), &[], &intent)
				.map_err(RuntimeError::from)?;
			let bytes = request.retained_bytes();
			let request = driver.hold(request, bytes)?;
			Ok(RoomsManagedAcquisition {
				driver,
				acquisition: request,
			}
			.into())
		})
	}
	/// Workspace decoding requires complete recipe coverage before any network work.
	#[wasm_bindgen(js_name = prepareConfigurationImport)]
	pub fn prepare_configuration_import(&self, expected: js_sys::JsString, raw: js_sys::JsString) -> js_sys::Promise {
		let input = (|| {
			let expected = revision(&scalar(expected, 20)?)?;
			let raw = scalar(raw, workspace::ConfigurationImport::MAX_BYTES)?;
			let imported = workspace::ConfigurationImport::decode(&raw).map_err(RuntimeError::invalid)?;
			validate_recipes(&imported.imports)?;
			Ok(((expected, Vec::new(), imported.intent), imported.imports, None))
		})();
		acquire(self, input)
	}
	/// Take a held room invitation up. Resolves to the prepared acquisition and
	/// the id of the conversation it opens, which is the room's own when the
	/// session already holds it.
	#[wasm_bindgen(js_name = prepareInvitedRoom)]
	pub fn prepare_invited_room(&self, invitation: js_sys::JsString) -> js_sys::Promise {
		let invitation = match scalar(invitation, 512) {
			Ok(invitation) => invitation,
			Err(error) => return rejected(error),
		};
		let workspace = self.workspace.clone();
		let driver = self.driver.clone();
		self.driver.submit(custody::MAX_AUTHORITY_BYTES, move |_| async move {
			let (acquisition, room) = workspace
				.prepare_invited_room(&invitation)
				.await
				.map_err(RuntimeError::from)?;
			let room = room
				.text()
				.as_str()
				.map(JsValue::from)
				.ok_or_else(|| RuntimeError::invalid("The invited room has an unreadable id"))?;
			let bytes = acquisition.retained_bytes();
			let acquisition = driver.hold(acquisition, bytes)?;
			Ok(js_sys::Array::of2(&RoomsManagedAcquisition { driver, acquisition }.into(), &room).into())
		})
	}
	/// Pasted recipes are transient input. Acquisition saves actual fetched
	/// capabilities and intent together, after checking the original held source.
	#[wasm_bindgen(js_name = prepareAcquisition)]
	pub fn prepare_acquisition(
		&self,
		expected: js_sys::JsString,
		imports: js_sys::JsString,
		releases: js_sys::JsString,
		intent: js_sys::JsString,
		source: Option<js_sys::JsString>,
	) -> js_sys::Promise {
		let input = (|| {
			let candidate = candidate(expected, releases, intent)?;
			let source = source
				.map(|raw| -> Result<custody::Coordinate> {
					let raw = scalar(raw, 256)?;
					let source = custody::Coordinate::decode(&raw)
						.map_err(|_| RuntimeError::invalid("Invalid source coordinate"))?;
					if source.role != custody::Role::SessionAccess {
						return Err(RuntimeError::invalid("An acquisition source must be session access"));
					}
					Ok(source)
				})
				.transpose()?;
			let raw = scalar(imports, 131072)?;
			let mut imports: Vec<Incoming> =
				serde_json::from_str(&raw).map_err(|_| RuntimeError::invalid("Invalid custody acquisition"))?;
			if imports.len() + usize::from(source.is_some())
				> rooms_application::content::session::records::FIELDS_PER_PAGE
			{
				return Err(RuntimeError::invalid("Custody acquisition exceeds one page"));
			}
			if source.is_some() && matches!(self.home, PublicationHome::LocalOwner) {
				prepare_local_recipes(&mut imports)?;
			} else {
				validate_recipes(&imports)?;
			}
			Ok((candidate, imports, source))
		})();
		acquire(self, input)
	}
}

fn prepare_local_recipes(imports: &mut [Incoming]) -> Result<()> {
	// A pasted room link contributes its exact capability and a public
	// directory recipe derived from the same locator.
	let [directory, room] = imports else {
		return validate_recipes(imports);
	};
	let directory_link = validate_recipe(directory)?;
	let room_link = validate_recipe(room)?;
	if directory.coordinate.role == custody::Role::DirectoryAccess
		&& room.coordinate.role == custody::Role::RoomAccess
		&& directory_link.swissnum == rooms_application::directory::NAME.as_bytes()
		&& directory_link.locator == room_link.locator
		&& let Some(uri) =
			rooms_glowcap::routes::browser_directory_reference(&directory_link).map_err(RuntimeError::from)?
	{
		directory.uri = uri;
	}
	Ok(())
}

pub(super) fn validate_recipes(imports: &[Incoming]) -> Result<()> {
	for entry in imports {
		validate_recipe(entry)?;
	}
	Ok(())
}

fn validate_recipe(entry: &Incoming) -> Result<glowcap::SturdyRef> {
	if entry.coordinate.role.live() || entry.uri.len() > glowcap::loam::ReferenceRequest::MAX_URI_BYTES {
		return Err(RuntimeError::invalid(
			"This acquisition requires a bounded durable capability recipe",
		));
	}
	glowcap::parse_sturdyref(&entry.uri, glowcap::CaptpVersion::V1_0).map_err(RuntimeError::from)
}
type AcquisitionInput = (
	(u64, Vec<custody::Coordinate>, workspace::Intent),
	Vec<Incoming>,
	Option<custody::Coordinate>,
);
fn acquire(owner: &RoomsManagedWorkspace, input: Result<AcquisitionInput>) -> js_sys::Promise {
	let ((expected, releases, mut intent), incoming, source) = match input {
		Ok(value) => value,
		Err(error) => return rejected(error),
	};
	let workspace = owner.workspace.clone();
	let driver = owner.driver.clone();
	let local = matches!(owner.home, PublicationHome::LocalOwner);
	owner
		.driver
		.submit(custody::MAX_AUTHORITY_BYTES + 131072, move |environment| async move {
			let mut imports = Vec::with_capacity(incoming.len() + usize::from(source.is_some()));
			if let Some(source) = source {
				imports.push(Import {
					coordinate: source,
					reference: workspace.reference().clone(),
					uri: None,
				});
			}
			for entry in incoming {
				let dial = async {
					if local && entry.coordinate.role == custody::Role::DirectoryAccess {
						environment.enliven_directory(&entry.uri).await
					} else {
						environment.enliven(&entry.uri).await
					}
				};
				let reference = environment
					.platform
					.within(rooms_application::room::authority::REQUEST_TIMEOUT_MS, dial)
					.await
					.ok_or_else(|| {
						RuntimeError::from(rooms_glowcap::client::Error::Timeout("Capability acquisition"))
					})??;
				imports.push(Import {
					coordinate: entry.coordinate,
					reference,
					uri: Some(entry.uri),
				});
			}
			workspace
				.resolve_imported_rooms(&mut imports, &mut intent)
				.await
				.map_err(RuntimeError::from)?;
			workspace
				.validate_room_authority_imports(&imports, &intent)
				.await
				.map_err(RuntimeError::from)?;
			let acquisition = workspace
				.prepare_acquisition(expected, imports, &releases, &intent)
				.map_err(RuntimeError::from)?;
			let bytes = acquisition.retained_bytes();
			let acquisition = driver.hold(acquisition, bytes)?;
			Ok(RoomsManagedAcquisition { driver, acquisition }.into())
		})
}
#[wasm_bindgen]
impl RoomsManagedCommand {
	/// Adopt a creation receipt as one room append through its original directory.
	#[wasm_bindgen(js_name = prepareCreatedRoomAcquisition)]
	pub fn prepare_created_room_acquisition(
		&self,
		expected: js_sys::JsString,
		mappings: js_sys::JsString,
		releases: js_sys::JsString,
		intent: js_sys::JsString,
		source: Option<js_sys::JsString>,
	) -> js_sys::Promise {
		let command = self.command.clone();
		result_acquisition(
			&self.driver,
			(expected, mappings, releases, intent, source),
			move |expected, imports, releases, intent, source| {
				command
					.prepare_result_acquisition_with_source(expected, imports, releases, intent, source)?
					.created_room()
			},
		)
	}
	/// Results stay in Loam. Exact coordinates select them without re-fetching a
	/// URI, exposing private actors, or sending the original effect a second time.
	#[wasm_bindgen(js_name = prepareResultAcquisition)]
	pub fn prepare_result_acquisition(
		&self,
		expected: js_sys::JsString,
		mappings: js_sys::JsString,
		releases: js_sys::JsString,
		intent: js_sys::JsString,
		source: Option<js_sys::JsString>,
	) -> js_sys::Promise {
		let command = self.command.clone();
		result_acquisition(
			&self.driver,
			(expected, mappings, releases, intent, source),
			move |expected, imports, releases, intent, source| {
				command.prepare_result_acquisition_with_source(expected, imports, releases, intent, source)
			},
		)
	}
}
#[wasm_bindgen]
pub struct RoomsManagedResultAcquisition {
	driver: Driver,
	request: Held<ResultAcquisition<Platform>>,
}
#[wasm_bindgen]
impl RoomsManagedResultAcquisition {
	/// A conflict proves no result adoption. Unknown outcomes reject and retain
	/// this candidate. Only a proved conflict permits another preparation.
	pub fn submit(&self) -> js_sys::Promise {
		let request = self.request.clone();
		self.driver
			.submit(0, move |_| async move { outcome::acquisition(request.submit().await) })
	}
}

pub(super) fn result_acquisition(
	driver: &Driver,
	raw: (
		js_sys::JsString,
		js_sys::JsString,
		js_sys::JsString,
		js_sys::JsString,
		Option<js_sys::JsString>,
	),
	prepare: impl FnOnce(
		u64,
		&[ResultImport],
		&[custody::Coordinate],
		&workspace::Intent,
		Option<custody::FieldKey<custody::SessionAccess>>,
	) -> glowcap::Result<ResultAcquisition<Platform>>
	+ 'static,
) -> js_sys::Promise {
	let (expected, mappings, releases, intent, source) = raw;
	let input = (|| {
		let candidate = candidate(expected, releases, intent)?;
		let raw = scalar(mappings, 32768)?;
		let pairs: Vec<[custody::Coordinate; 2]> =
			serde_json::from_str(&raw).map_err(|_| RuntimeError::invalid("Invalid result selection"))?;
		if pairs.len() > rooms_application::content::session::records::FIELDS_PER_PAGE {
			return Err(RuntimeError::invalid("Result selection exceeds one page"));
		}
		let imports: Vec<_> = pairs
			.into_iter()
			.map(|[result, destination]| ResultImport { result, destination })
			.collect();
		Ok((candidate, imports))
	})();
	let ((expected, releases, intent), imports) = match input {
		Ok(value) => value,
		Err(error) => return rejected(error),
	};
	let source = match source
		.map(|value| {
			let value = scalar(value, 1024)?;
			let coordinate = custody::Coordinate::decode(&value)
				.map_err(|_| RuntimeError::invalid("Invalid worker source custody"))?;
			if coordinate.role != custody::Role::SessionAccess {
				return Err(RuntimeError::invalid("Worker source must select session access"));
			}
			Ok(coordinate.key.retag())
		})
		.transpose()
	{
		Ok(source) => source,
		Err(error) => return rejected(error),
	};
	let owner = driver.clone();
	driver.submit(custody::MAX_AUTHORITY_BYTES + 32768, move |_| async move {
		let request = prepare(expected, &imports, &releases, &intent, source).map_err(RuntimeError::from)?;
		let bytes = request.retained_bytes();
		let request = owner.hold(request, bytes)?;
		Ok(RoomsManagedResultAcquisition { driver: owner, request }.into())
	})
}
