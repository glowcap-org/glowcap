//! The recorder identity this device keeps beside its archive.
use super::{Database, Error, Operation, database::schema::META};
use rooms_application::text::DocumentText;
use rooms_runtime::entropy::Entropy;
use wasm_bindgen::JsValue;
use web_sys::IdbTransactionMode;
const SOURCE: &str = "source";
fn valid(value: &DocumentText) -> bool {
	let mut count = 0;
	for unit in value.utf16() {
		count += 1;
		if count > 128 || unit <= 0x1f || (0x7f..=0x9f).contains(&unit) {
			return false;
		}
	}
	count != 0
}
fn identity(value: JsValue) -> Result<DocumentText, Error> {
	if !value.is_object() || value.is_null() {
		return Err(Error::Invalid("invalid history identity"));
	}
	let object = js_sys::Object::from(value);
	if js_sys::Object::keys(&object).length() != 2
		|| js_sys::Reflect::get(&object, &"key".into())? != JsValue::from_str(SOURCE)
	{
		return Err(Error::Invalid("invalid history identity"));
	}
	let value = js_sys::Reflect::get(&object, &"value".into())?;
	if !value.is_string() {
		return Err(Error::Invalid("invalid history identity"));
	}
	let text = js_sys::JsString::from(value);
	if text.length() == 0 || text.length() > 128 {
		return Err(Error::Invalid("invalid history identity"));
	}
	let units: Vec<u16> = (0..text.length()).map(|at| text.char_code_at(at) as u16).collect();
	let text = DocumentText::from_utf16(&units);
	if !valid(&text) {
		return Err(Error::Invalid("invalid history identity"));
	}
	Ok(text)
}
fn row(value: DocumentText) -> Result<JsValue, Error> {
	let object = js_sys::Object::new();
	let units: Vec<_> = value.utf16().collect();
	js_sys::Reflect::set(&object, &"key".into(), &SOURCE.into())?;
	js_sys::Reflect::set(&object, &"value".into(), &js_sys::JsString::from_char_code(&units))?;
	Ok(object.into())
}
fn fresh(entropy: &mut impl Entropy) -> Result<DocumentText, Error> {
	let mut bytes = [0u8; 16];
	entropy
		.fill(&mut bytes)
		.map_err(|_| Error::Invalid("history identity entropy unavailable"))?;
	bytes[6] = (bytes[6] & 0x0f) | 0x40;
	bytes[8] = (bytes[8] & 0x3f) | 0x80;
	const HEX: &[u8; 16] = b"0123456789abcdef";
	let mut text = String::with_capacity(36);
	for (i, byte) in bytes.iter().enumerate() {
		if matches!(i, 4 | 6 | 8 | 10) {
			text.push('-');
		}
		text.push(char::from(HEX[usize::from(byte >> 4)]));
		text.push(char::from(HEX[usize::from(byte & 0x0f)]));
	}
	Ok(text.into())
}
impl Database {
	/// The source this device records under, made on its first use.
	pub async fn source(&self, entropy: &mut impl Entropy) -> Result<DocumentText, Error> {
		let initial = fresh(entropy)?;
		let mut operation = Operation::start(self, &[META], IdbTransactionMode::Readwrite, initial, |steps| {
			steps.request(steps.store(META)?.get(&SOURCE.into())?, move |steps, value| {
				if value.is_undefined() {
					steps.data(|value| {
						steps.store(META)?.put(&row(value.clone())?)?;
						Ok(())
					})
				} else {
					steps.data(|held| {
						*held = identity(value)?;
						Ok(())
					})
				}
			})
		})?;
		operation.wait().await
	}
}
