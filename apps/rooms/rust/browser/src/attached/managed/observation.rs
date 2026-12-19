//! Registration, cursor and cancellation remain exact independently held
//! capabilities. A UI retry submits the same sequence and source.
use super::*;
use glowcap::loam::{ObservationCursor, ObservedDescription};
use rooms_glowcap::client::{
	access::ObservationRequest,
	workspace::{Sample, WorkspaceSnapshots},
};
use rooms_runtime::Error as RuntimeError;

#[wasm_bindgen]
impl RoomsManagedWorkspace {
	#[wasm_bindgen(js_name = prepareObservation)]
	pub fn prepare_observation(&self) -> js_sys::Promise {
		let workspace = self.workspace.clone();
		let driver = self.driver.clone();
		self.driver.submit(0, move |environment| async move {
			let sequence = workspace.mutation_sequence().await.map_err(RuntimeError::from)?;
			use rooms_runtime::entropy::Entropy;
			let mut identity = [0; 16];
			environment
				.platform
				.clone()
				.fill(&mut identity)
				.map_err(RuntimeError::platform)?;
			let request = ObservationRequest::new_live(sequence, identity).map_err(RuntimeError::from)?;
			let request = driver.hold(request, size_of::<ObservationRequest>() + 12 + 16)?;
			Ok(RoomsManagedObservationRequest {
				driver,
				workspace,
				request,
			}
			.into())
		})
	}
}
#[wasm_bindgen]
pub struct RoomsManagedObservationRequest {
	driver: Driver,
	workspace: Held<Workspace<Platform>>,
	request: Held<ObservationRequest>,
}
#[wasm_bindgen]
impl RoomsManagedObservationRequest {
	pub fn submit(&self) -> js_sys::Promise {
		let workspace = self.workspace.clone();
		let request = self.request.clone();
		let driver = self.driver.clone();
		self.driver.submit(0, move |_| async move {
			let source = (*workspace)
				.clone()
				.snapshots(&request)
				.await
				.map_err(RuntimeError::from)?;
			let source = driver.hold(source, size_of::<WorkspaceSnapshots<Platform>>())?;
			Ok(RoomsManagedObservation { driver, source }.into())
		})
	}
}
#[wasm_bindgen]
pub struct RoomsManagedObservation {
	driver: Driver,
	source: Held<WorkspaceSnapshots<Platform>>,
}
fn cursor(raw: js_sys::Uint8Array) -> Result<ObservationCursor> {
	if raw.length() != 56 {
		return Err(RuntimeError::invalid("Invalid observation cursor"));
	}
	let mut cursor = [0; 56];
	raw.copy_to(&mut cursor);
	Ok(cursor)
}
#[wasm_bindgen]
impl RoomsManagedObservation {
	/// Null means an edit raced the read. A confirmed
	/// denial returns a populated status with a null snapshot.
	pub fn confirmed(&self, position: Option<js_sys::Uint8Array>) -> js_sys::Promise {
		let position = match position.map(cursor).transpose() {
			Ok(position) => position,
			Err(error) => return rejected(error),
		};
		let source = self.source.clone();
		self.driver.submit(56, move |_| async move {
			let (reply, addressed) = match source.addressed(position).await {
				Ok(Sample::Current(reply, snapshot)) => (reply, Some(snapshot)),
				Ok(Sample::Unavailable(reply, _)) => (reply, None),
				Ok(Sample::Stale(_)) => return Ok(JsValue::NULL),
				Err(error) => return Err(RuntimeError::from(error)),
			};
			let output = project(reply.view())?;
			let snapshot = addressed
				.as_ref()
				.map(project_snapshot)
				.transpose()?
				.unwrap_or(JsValue::NULL);
			js_sys::Reflect::set(&output, &"snapshot".into(), &snapshot)
				.map_err(|_| RuntimeError::invalid("Workspace snapshot projection failed"))?;
			Ok(output)
		})
	}
	pub fn poll(&self, position: Option<js_sys::Uint8Array>) -> js_sys::Promise {
		let position = match position.map(cursor).transpose() {
			Ok(position) => position,
			Err(error) => return rejected(error),
		};
		let source = self.source.clone();
		self.driver.submit(56, move |_| async move {
			let reply = source
				.observation()
				.poll(position.as_ref())
				.await
				.map_err(RuntimeError::from)?;
			project(reply.view())
		})
	}
	pub fn receive(&self, position: js_sys::Uint8Array) -> js_sys::Promise {
		let position = match cursor(position) {
			Ok(position) => position,
			Err(error) => return rejected(error),
		};
		let source = self.source.clone();
		self.driver.submit(56, move |_| async move {
			let reply = source
				.observation()
				.receive(&position)
				.await
				.map_err(RuntimeError::from)?;
			project(reply.view())
		})
	}
	/// Free releases local custody. Cancel retires the durable registration and
	/// keeps this exact handle available if its acknowledgement is lost.
	pub fn cancel(&self) -> js_sys::Promise {
		let source = self.source.clone();
		self.driver.submit(0, move |_| async move {
			source
				.observation()
				.cancel()
				.await
				.map(Into::into)
				.map_err(RuntimeError::from)
		})
	}
}
fn project(view: glowcap::loam::ObservationDescription<'_>) -> Result<JsValue> {
	let source = match view.source {
		ObservedDescription::Control(control) => projection::control(control),
		ObservedDescription::Use(access) => projection::use_access(access),
	};
	let output = json(&serde_json::json!({"source": source, "changed": view.changed, "resync": view.resync, "notices": {"access": view.notices.access, "target": view.notices.target, "inventory": view.notices.inventory, "management": view.notices.management, "subtree": view.notices.subtree}}).to_string())?;
	js_sys::Reflect::set(
		&output,
		&"cursor".into(),
		&js_sys::Uint8Array::from(view.cursor.as_slice()),
	)
	.map_err(|_| RuntimeError::invalid("Observation cursor projection failed"))?;
	Ok(output)
}
