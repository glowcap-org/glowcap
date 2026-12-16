//! Project typed runtime failures once at the JavaScript boundary.
use rooms_application::failure::FailureCode;
use rooms_runtime::Error;
use wasm_bindgen::prelude::*;

#[wasm_bindgen]
extern "C" {
	#[wasm_bindgen(extends = js_sys::Error)]
	type BrowserError;
	#[wasm_bindgen(method, setter, structural)]
	fn set_status(this: &BrowserError, status: Option<i32>);
	#[wasm_bindgen(method, setter, structural)]
	fn set_reason(this: &BrowserError, reason: &str);
	#[wasm_bindgen(method, setter, structural)]
	fn set_code(this: &BrowserError, code: Option<&str>);
	#[wasm_bindgen(method, setter, structural)]
	fn set_detail(this: &BrowserError, detail: &str);
	#[wasm_bindgen(method, setter, structural, js_name = retryAfterMs)]
	fn set_retry_after_ms(this: &BrowserError, delay: Option<f64>);
	#[wasm_bindgen(method, setter, structural)]
	fn set_scope(this: &BrowserError, scope: Option<&str>);
	#[wasm_bindgen(method, setter, structural)]
	fn set_owner(this: &BrowserError, owner: Option<&str>);
}

pub(crate) fn js_error(error: &Error) -> JsValue {
	let projection = error.projection();
	let result: BrowserError = js_sys::Error::new(&error.to_string()).unchecked_into();
	result.set_status(projection.status);
	result.set_reason(&projection.reason);
	result.set_code(projection.code.map(FailureCode::wire));
	result.set_detail(&projection.detail);
	result.set_retry_after_ms(projection.advice.map(|advice| advice.retry_ms as f64));
	result.set_scope(projection.advice.map(|advice| advice.class.name()));
	result.set_owner(
		projection
			.advice
			.and_then(|advice| advice.owner.map(|owner| owner.name())),
	);
	result.into()
}
