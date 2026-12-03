//! One browser display budget and Blob materializer for live and archived
//! readers. Chunks cross Wasm once. The URL owns its charge until retirement.
use crate::attached::{Environment, Result, observation::call};
use rooms_application::files::{
	CHUNK_BYTES,
	receiving::{Charge, blob_type},
};
use rooms_runtime::Error as RuntimeError;
use wasm_bindgen::prelude::*;

pub(crate) trait Reader {
	async fn read(&mut self, offset: u64, maximum: usize) -> Result<Vec<u8>>;
}

#[wasm_bindgen]
pub struct RoomsBrowserFileView {
	url: String,
	blob: web_sys::Blob,
	charge: Option<Charge>,
}
#[wasm_bindgen]
impl RoomsBrowserFileView {
	#[wasm_bindgen(getter)]
	pub fn url(&self) -> String {
		self.url.clone()
	}
	/// The bytes behind `url`, for a page that draws from them, as an SVG's
	/// picture is. The page's policy lets it fetch no `blob:` URL.
	#[wasm_bindgen(getter)]
	pub fn blob(&self) -> web_sys::Blob {
		self.blob.clone()
	}
	pub fn release(&mut self) -> std::result::Result<(), JsValue> {
		if self.charge.is_some() {
			web_sys::Url::revoke_object_url(&self.url)?;
			self.charge.take();
		}
		Ok(())
	}
}
impl Drop for RoomsBrowserFileView {
	fn drop(&mut self) {
		let _ = self.release();
	}
}

pub(crate) async fn materialize(
	environment: &Environment,
	mut reader: impl Reader,
	size: usize,
	mime: &str,
	progress: Option<js_sys::Function>,
) -> Result<JsValue> {
	let mut charge = environment.displays.reserve(size).ok_or_else(|| {
		RuntimeError::exhausted(
			"Rooms displayed files fill the receiver budget; close an existing file view before retrying",
		)
	})?;
	let chunks = js_sys::Array::new();
	let mut offset = 0;
	while offset < size {
		let length = CHUNK_BYTES.min(size - offset);
		let bytes = reader.read(offset as u64, length).await?;
		if bytes.len() != length {
			return Err(RuntimeError::invalid("Rooms file returned an incomplete span"));
		}
		chunks.push(&js_sys::Uint8Array::from(bytes.as_slice()));
		offset += length;
		if let Some(progress) = &progress {
			call(progress, (offset as f64).into())?;
		}
	}
	let options = web_sys::BlobPropertyBag::new();
	options.set_type(blob_type(mime));
	let blob = web_sys::Blob::new_with_u8_array_sequence_and_options(&chunks, &options)
		.map_err(|_| RuntimeError::platform_message("Rooms file could not be materialized"))?;
	let url = web_sys::Url::create_object_url_with_blob(&blob)
		.map_err(|_| RuntimeError::platform_message("Rooms file view could not be opened"))?;
	charge.captured();
	Ok(RoomsBrowserFileView {
		url,
		blob,
		charge: Some(charge),
	}
	.into())
}
