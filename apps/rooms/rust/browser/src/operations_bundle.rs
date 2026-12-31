//! Presentation transfer for the shared operations-bundle grammar.
use crate::js_text::{Refusal, scalar};
use rooms_application::server::operations::bundle::{Draft, Invalid, MAX_BUNDLE_BYTES};
use wasm_bindgen::prelude::*;

fn text(raw: &js_sys::JsString) -> Result<String, JsValue> {
	scalar(raw, MAX_BUNDLE_BYTES).map_err(|refusal| {
		js_sys::Error::new(&match refusal {
			Refusal::TooLong => Invalid::BundleLimit.to_string(),
			Refusal::Malformed => "Operations capabilities must contain Unicode scalar text.".into(),
		})
		.into()
	})
}
fn project(draft: Draft) -> String {
	serde_json::json!({
		"entries": draft.entries().map(|(cap, uri)| (cap.id, uri)).collect::<Vec<_>>(),
		"ready": draft.ready(),
		"formatted": draft.format(),
	})
	.to_string()
}
#[wasm_bindgen(js_name = operationsBundleDraft)]
pub fn operations_bundle_draft(raw: js_sys::JsString) -> Result<String, JsValue> {
	Draft::parse(&text(&raw)?, false)
		.map(project)
		.map_err(|error| js_sys::Error::new(&error.to_string()).into())
}
#[wasm_bindgen(js_name = operationsBundleEntries)]
pub fn operations_bundle_entries(raw: js_sys::JsString) -> Result<String, JsValue> {
	let entries: Vec<(String, String)> =
		serde_json::from_str(&text(&raw)?).map_err(|_| js_sys::Error::new("Invalid operations bundle entries."))?;
	let mut draft = Draft::default();
	for (capability, swiss) in entries {
		draft
			.insert(&capability, &swiss)
			.map_err(|error| js_sys::Error::new(&error.to_string()))?;
	}
	Ok(project(draft))
}
