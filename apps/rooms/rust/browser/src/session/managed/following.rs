//! The browser owns an opaque follow of the live object a line links.
use super::*;
use rooms_application::{
	live::{
		self,
		following::{ChildStamp, ControlStamp, MAX_UNDER, Unwanted, Wanted},
		hosting::MAX_CALL_BYTES,
	},
	room::subject::MAX_LINK,
	word::{MAX_WORD_BYTES, Word},
};
use rooms_glowcap::client::workspace::Follow;
use rooms_runtime::Error as RuntimeError;

#[wasm_bindgen]
impl RoomsManagedWorkspace {
	/// Asks the session for a follow of the object a line links, or of one
	/// reached from it by `under`: each step a `[number, kind]` pair naming
	/// the object opened under that number. With `calls` the follow also
	/// calls the object's controls, which the session grants only an access
	/// that may interact.
	#[wasm_bindgen(js_name = liveFollowing)]
	pub fn live_following(
		&self,
		kind: js_sys::JsString,
		link: js_sys::JsString,
		depth: js_sys::JsString,
		under: js_sys::Array,
		calls: bool,
		parent: Option<js_sys::JsString>,
	) -> js_sys::Promise {
		let input = (|| {
			let parent = parent.map(read_stamp).transpose()?.map(ChildStamp::from_words);
			let kind = scalar(kind, MAX_WORD_BYTES)?;
			let link = scalar(link, MAX_LINK)?;
			let depth = scalar(depth, MAX_WORD_BYTES)?;
			let linked = Wanted::new(&kind, &link, &depth).map_err(RuntimeError::invalid_by)?;
			if under.length() as usize > MAX_UNDER {
				return Err(RuntimeError::invalid_by(Unwanted::Under));
			}
			let wanted = under.iter().try_fold(linked, |wanted, step| {
				let shape = || RuntimeError::invalid("Each step beneath a link is a number and a kind");
				let step = step.dyn_into::<js_sys::Array>().map_err(|_| shape())?;
				let number = step.get(0).as_f64();
				let number =
					number.filter(|number| number.fract() == 0.0 && (0.0..=f64::from(u32::MAX)).contains(number));
				let number = live::Held(number.ok_or_else(shape)? as u32);
				let kind = step.get(1).dyn_into::<js_sys::JsString>().map_err(|_| shape())?;
				wanted
					.under(number, &scalar(kind, MAX_WORD_BYTES)?)
					.map_err(RuntimeError::invalid_by)
			})?;
			Ok((wanted, parent))
		})();
		let (wanted, parent) = match input {
			Ok(input) => input,
			Err(error) => return rejected(error),
		};
		let driver = self.driver.clone();
		let workspace = self.workspace.clone();
		let bytes = wanted.link().len() + wanted.path().len() * MAX_WORD_BYTES + 256;
		self.driver.submit(bytes, move |_| async move {
			let asked = match (parent, calls) {
				(Some(parent), calls) => workspace.live_child(&wanted, parent, calls).await,
				(None, true) => workspace.live_calling(&wanted).await,
				(None, false) => workspace.live_following(&wanted).await,
			};
			let follow = asked.map_err(RuntimeError::from)?;
			let follow = driver.hold(follow, size_of::<Follow<Platform>>())?;
			Ok(RoomsManagedFollow { driver, follow }.into())
		})
	}
}
#[wasm_bindgen]
/// One opaque follow owns the reference to its session's hold on one
/// followed object. The session keeps the hold's state: it answers one read
/// at a time and refuses every read after a release. Driver::hold charges
/// handle count and the fixed Follow size until JavaScript drops the handle,
/// so retention cannot create an unbounded set of holds. A handle dropped
/// without a release leaves the session to let go once the hold goes unread
/// for as long as a request may take.
pub struct RoomsManagedFollow {
	driver: Driver,
	follow: Held<Follow<Platform>>,
}
#[wasm_bindgen]
impl RoomsManagedFollow {
	/// Answers null when the object did not change while the read waited.
	/// Otherwise `{stopped, copy, current, children}`: why the follow stopped or null, and the
	/// copy as `{revision, state}` or null. The revision is decimal text and
	/// the state is the kind's text.
	pub fn read(&self) -> js_sys::Promise {
		let follow = self.follow.clone();
		self.driver.submit(0, move |_| async move {
			let Some(view) = follow.read().await.map_err(RuntimeError::from)? else {
				return Ok(JsValue::NULL);
			};
			let copy = match &view.copy {
				Some(copy) => {
					let state = std::str::from_utf8(&copy.state)
						.map_err(|_| RuntimeError::invalid("The followed object's state is not text"))?;
					object([("revision", copy.revision.to_string().into()), ("state", state.into())])?
				}
				None => JsValue::NULL,
			};
			let stopped = view.stopped.map_or(JsValue::NULL, |stopped| stopped.word().into());
			let current = view.current.map_or(JsValue::NULL, |stamp| write_stamp(stamp.words()));
			let children = view.children.map_or(JsValue::NULL, |stamp| write_stamp(stamp.words()));
			object([
				("stopped", stopped),
				("copy", copy),
				("current", current),
				("children", children),
			])
		})
	}
	/// Calls the control the copy names by `control` and answers its outcome
	/// as text. The call rejects with the line that refused it: the control's
	/// own, the session's for a control its copy no longer names, or a
	/// follow asked without calls. A refused call changed nothing.
	pub fn call(
		&self,
		stamp: js_sys::JsString,
		control: u32,
		verb: js_sys::JsString,
		body: js_sys::JsString,
	) -> js_sys::Promise {
		let input = (|| {
			let verb = scalar(verb, MAX_WORD_BYTES)?;
			let verb = Word::new(&verb).ok_or_else(|| RuntimeError::invalid("A control's verb is a word"))?;
			Ok((
				ControlStamp::from_words(read_stamp(stamp)?),
				verb,
				scalar(body, MAX_CALL_BYTES)?,
			))
		})();
		let (stamp, verb, body) = match input {
			Ok(input) => input,
			Err(error) => return rejected(error),
		};
		let follow = self.follow.clone();
		self.driver.submit(body.len(), move |_| async move {
			let outcome = follow.call(stamp, live::Held(control), verb, body.as_bytes()).await;
			let outcome = String::from_utf8(outcome.map_err(RuntimeError::from)?)
				.map_err(|_| RuntimeError::invalid("The control's outcome is not text"))?;
			Ok(outcome.into())
		})
	}
	/// Lets the object go. The session refuses a read in flight and every
	/// read after, and a second release changes nothing.
	pub fn release(&self) -> js_sys::Promise {
		let follow = self.follow.clone();
		self.driver.submit(0, move |_| async move {
			follow.release().await.map_err(RuntimeError::from)?;
			Ok(JsValue::UNDEFINED)
		})
	}
}
fn write_stamp([id, attempt, issued]: [u64; 3]) -> JsValue {
	format!("{id}:{attempt}:{issued}").into()
}

fn read_stamp(stamp: js_sys::JsString) -> Result<[u64; 3]> {
	// Three decimal u64s and two separators.
	let stamp = scalar(stamp, 62)?;
	let mut words = [0; 3];
	let mut parts = stamp.split(':');
	let invalid = || RuntimeError::invalid("The followed display stamp is invalid");
	for word in &mut words {
		*word = parts.next().ok_or_else(invalid)?.parse().map_err(|_| invalid())?;
	}
	if parts.next().is_some() {
		return Err(invalid());
	}
	Ok(words)
}

/// A plain object of the fields a view answers with.
fn object<const N: usize>(fields: [(&str, JsValue); N]) -> Result<JsValue> {
	let object = js_sys::Object::new().into();
	for (name, value) in fields {
		super::super::view::set(&object, name, value)?;
	}
	Ok(object)
}
