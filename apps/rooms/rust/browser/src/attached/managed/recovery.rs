//! Cold receipt inspection restores the exact initiating endpoint's intent.
//! Descriptive rows cannot select a sibling grant or recreate a lost executor.
use super::*;
use rooms_glowcap::client::workspace::{RecoveredEffect, Release};
use rooms_runtime::Error as RuntimeError;

/// The session's answer to a release, as its word (`RECEIPT_RELEASES` in the
/// page's session content mirror). `running` changed nothing: the executor
/// settles or pauses by itself, and a release asked again after that answers
/// `released`. `kept` changed nothing either: the receipt's result was
/// adopted, so the workspace holds it and the receipt holds no place. A
/// refusal stays a rejection.
fn released(answer: Release) -> JsValue {
	answer.wire().into()
}

#[wasm_bindgen]
impl RoomsManagedWorkspace {
	pub fn effects(&self) -> js_sys::Promise {
		let workspace = self.workspace.clone();
		self.driver.submit(0, move |_| async move {
			let rows = workspace.effects().await.map_err(RuntimeError::from)?;
			json(
				&serde_json::to_string(
					&rows
						.into_iter()
						.map(
							|row| serde_json::json!({"operation": row.operation, "status": row.status.wire(), "resumable": row.resumable, "released": row.released}),
						)
						.collect::<Vec<_>>(),
				)
				.map_err(|_| RuntimeError::invalid("Invalid receipt inventory"))?,
			)
		})
	}
	#[wasm_bindgen(js_name = recoverEffect)]
	pub fn recover_effect(&self, operation: js_sys::JsString) -> js_sys::Promise {
		let operation = match scalar(operation, 128) {
			Ok(operation) => operation,
			Err(error) => return rejected(error),
		};
		let workspace = self.workspace.clone();
		let driver = self.driver.clone();
		self.driver.submit(operation.len(), move |_| async move {
			let effect = workspace.recover_effect(&operation).await.map_err(RuntimeError::from)?;
			let Some(effect) = effect else {
				return Ok(JsValue::UNDEFINED);
			};
			let bytes = effect.retained_bytes();
			let effect = driver.hold(effect, bytes)?;
			Ok(RoomsManagedRecoveredEffect { driver, effect }.into())
		})
	}
}
#[wasm_bindgen]
pub struct RoomsManagedRecoveredEffect {
	driver: Driver,
	effect: Held<RecoveredEffect<Platform>>,
}
#[wasm_bindgen]
impl RoomsManagedRecoveredEffect {
	pub fn adopted(&self) -> js_sys::Promise {
		let effect = self.effect.clone();
		self.driver.submit(0, move |_| async move {
			effect.adopted().await.map(Into::into).map_err(RuntimeError::from)
		})
	}
	#[wasm_bindgen(js_name = originalIntent)]
	pub fn original_intent(&self) -> core::result::Result<JsValue, JsValue> {
		json(self.effect.canonical()).map_err(|error| js_error(&error))
	}
	/// Whether this receipt's command is local: once it reads `committed`,
	/// its result is `null` and it retains nothing, so the page has its whole
	/// answer and asks the session nothing more about it.
	#[wasm_bindgen(getter)]
	pub fn local(&self) -> bool {
		self.effect.local()
	}
	pub fn status(&self) -> js_sys::Promise {
		let effect = self.effect.clone();
		self.driver.submit(0, move |_| async move {
			effect
				.status()
				.await
				.map(|status| status.wire().into())
				.map_err(RuntimeError::from)
		})
	}
	pub fn result(&self) -> js_sys::Promise {
		let effect = self.effect.clone();
		self.driver
			.submit(0, move |_| async move { outcome::result(effect.result().await) })
	}
	pub fn receive(&self) -> js_sys::Promise {
		let effect = self.effect.clone();
		self.driver.submit(0, move |_| async move {
			effect
				.receive()
				.await
				.map(|status| status.wire().into())
				.map_err(RuntimeError::from)
		})
	}
	#[wasm_bindgen(js_name = prepareResultAcquisition)]
	pub fn prepare_result_acquisition(
		&self,
		expected: js_sys::JsString,
		mappings: js_sys::JsString,
		releases: js_sys::JsString,
		intent: js_sys::JsString,
		source: Option<js_sys::JsString>,
	) -> js_sys::Promise {
		let effect = self.effect.clone();
		super::acquisition::result_acquisition(
			&self.driver,
			(expected, mappings, releases, intent, source),
			move |expected, imports, releases, intent, source| {
				effect.prepare_result_acquisition_with_source(expected, imports, releases, intent, source)
			},
		)
	}
	#[wasm_bindgen(js_name = prepareCreatedRoomAcquisition)]
	pub fn prepare_created_room_acquisition(
		&self,
		expected: js_sys::JsString,
		mappings: js_sys::JsString,
		releases: js_sys::JsString,
		intent: js_sys::JsString,
		source: Option<js_sys::JsString>,
	) -> js_sys::Promise {
		let effect = self.effect.clone();
		super::acquisition::result_acquisition(
			&self.driver,
			(expected, mappings, releases, intent, source),
			move |expected, imports, releases, intent, source| {
				effect
					.prepare_result_acquisition_with_source(expected, imports, releases, intent, source)?
					.created_room()
			},
		)
	}

	pub fn resume(&self) -> js_sys::Promise {
		let effect = self.effect.clone();
		self.driver.submit(0, move |_| async move {
			effect
				.resume()
				.await
				.map(|status| status.wire().into())
				.map_err(RuntimeError::from)
		})
	}
	/// Give up on this receipt for good, resolving to the session's word
	/// (`released`, `running`, or `kept`). See `RecoveredEffect::release`.
	pub fn release(&self) -> js_sys::Promise {
		let effect = self.effect.clone();
		self.driver.submit(0, move |_| async move {
			effect.release().await.map(released).map_err(RuntimeError::from)
		})
	}
}
#[wasm_bindgen]
impl RoomsManagedCommand {
	pub fn adopted(&self) -> js_sys::Promise {
		let command = self.command.clone();
		self.driver.submit(0, move |_| async move {
			command.adopted().await.map(Into::into).map_err(RuntimeError::from)
		})
	}
	#[wasm_bindgen(js_name = originalIntent)]
	pub fn original_intent(&self) -> core::result::Result<JsValue, JsValue> {
		json(self.command.canonical()).map_err(|error| js_error(&error))
	}
	/// Whether this receipt's command is local: once it reads `committed`,
	/// its result is `null` and it retains nothing, so the page has its whole
	/// answer and asks the session nothing more about it.
	#[wasm_bindgen(getter)]
	pub fn local(&self) -> bool {
		self.command.local()
	}
	/// Give this command's receipt back for good, resolving to the session's
	/// word as a recovered receipt's `release` does. The page calls it once
	/// the result is read and the workspace already holds what the result
	/// would add.
	pub fn release(&self) -> js_sys::Promise {
		let command = self.command.clone();
		self.driver.submit(0, move |_| async move {
			command.release().await.map(released).map_err(RuntimeError::from)
		})
	}
}
