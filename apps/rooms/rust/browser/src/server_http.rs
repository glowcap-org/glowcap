//! HTTP reads from the selected Rooms server. The browser sends its login on
//! that server's own page. A page hosted elsewhere reads anonymously first and
//! sends the login only to a server that did not let it read.
use js_sys::{JsString, Promise, futures::JsFuture};
use serde::Serialize;
use wasm_bindgen::{JsCast, prelude::*};
use web_sys::{
	AbortSignal, RequestCache, RequestCredentials, RequestInit, RequestMode, RequestRedirect, Response, ResponseType,
	Url,
};

#[wasm_bindgen]
extern "C" {
	#[wasm_bindgen(catch, js_name = fetch)]
	fn fetch(input: &str, options: &RequestInit) -> Result<Promise, JsValue>;
}

/// Why a read brought back no response.
pub(crate) enum Unread {
	/// The server redirected the read. A sign-in gateway does that to a browser
	/// it has not let in.
	Redirected,
	Failed(JsValue),
}
impl From<JsValue> for Unread {
	fn from(cause: JsValue) -> Self {
		Self::Failed(cause)
	}
}

/// Read `address`, with the browser's login when the anonymous read fails or
/// is refused for want of one. A server on another origin that answers the
/// first read is never sent a cookie. Neither read follows a redirect. The second reports one the
/// browser shows this page: a redirect from another origin that does not list
/// the page fails like any other hidden reply.
pub(crate) async fn get(address: &str, signal: &AbortSignal) -> Result<Response, Unread> {
	let anonymous = Read {
		mode: RequestMode::Cors,
		credentials: RequestCredentials::SameOrigin,
		redirect: RequestRedirect::Error,
	};
	let refused = match anonymous.send(address, signal).await {
		Ok(reply) if matches!(reply.status(), 401 | 403) => Some(reply),
		Err(_unreadable) if !signal.aborted() => None,
		reply => return Ok(reply?),
	};
	let signed_in = Read {
		credentials: RequestCredentials::Include,
		redirect: RequestRedirect::Manual,
		..anonymous
	};
	let response = match (signed_in.send(address, signal).await, refused) {
		// The refusal the page could read says more than a reply it can't.
		(Err(_unreadable), Some(refused)) => return Ok(refused),
		(reply, _) => reply?,
	};
	if response.type_() == ResponseType::Opaqueredirect {
		return Err(Unread::Redirected);
	}
	Ok(response)
}

#[derive(Clone, Copy)]
struct Read {
	mode: RequestMode,
	credentials: RequestCredentials,
	redirect: RequestRedirect,
}
impl Read {
	async fn send(self, address: &str, signal: &AbortSignal) -> Result<Response, JsValue> {
		let options = RequestInit::new();
		options.set_signal(Some(signal));
		options.set_mode(self.mode);
		options.set_credentials(self.credentials);
		options.set_redirect(self.redirect);
		options.set_cache(RequestCache::NoStore);
		JsFuture::from(fetch(address, &options)?).await?.dyn_into::<Response>()
	}
}

/// Whether anything answers at `address`. The page learns that much without
/// the server's permission, and never what the answer said.
async fn answers(address: &str, signal: &AbortSignal) -> bool {
	let blind = Read {
		mode: RequestMode::NoCors,
		credentials: RequestCredentials::Omit,
		redirect: RequestRedirect::Follow,
	};
	blind.send(address, signal).await.is_ok()
}

#[derive(Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
enum LocatorReply {
	Answers {
		directory: String,
	},
	/// It answered with something other than a Rooms directory.
	Elsewhere,
	/// It answered with an error this page may read.
	Refused {
		status: u16,
	},
	Redirected,
	/// It answered, and the browser keeps the answer from this page.
	Hidden,
	Unreachable,
	TimedOut,
}

/// What a server says to this page, shared by Settings and startup.
#[wasm_bindgen(js_name = locateRoomsServer)]
pub async fn locate(base: &str) -> Result<String, JsValue> {
	let address = Url::new_with_base("locator", base)?.href();
	let signal = AbortSignal::timeout_with_u32(rooms_application::web_front::ANSWER_TIMEOUT_MS);
	let reply = match locator_reply(&address, &signal).await {
		Ok(reply) => reply,
		Err(Unread::Redirected) => LocatorReply::Redirected,
		Err(Unread::Failed(_)) if !signal.aborted() && answers(&address, &signal).await => LocatorReply::Hidden,
		Err(Unread::Failed(_)) if signal.aborted() => LocatorReply::TimedOut,
		Err(Unread::Failed(_)) => LocatorReply::Unreachable,
	};
	serde_json::to_string(&reply).map_err(|error| js_sys::Error::new(&error.to_string()).into())
}

async fn locator_reply(address: &str, signal: &AbortSignal) -> Result<LocatorReply, Unread> {
	let response = get(address, signal).await?;
	if !response.ok() {
		if let Some(body) = response.body() {
			JsFuture::from(body.cancel()).await?;
		}
		return Ok(match response.status() {
			404 => LocatorReply::Elsewhere,
			status => LocatorReply::Refused { status },
		});
	}
	let body = JsFuture::from(response.text()?).await?.dyn_into::<JsString>()?;
	let Some(text) = crate::js_text::address_text(body) else {
		return Ok(LocatorReply::Elsewhere);
	};
	Ok(match rooms_glowcap::routes::browser_directory(text.trim()) {
		Ok(Some(directory)) => LocatorReply::Answers { directory },
		_ => LocatorReply::Elsewhere,
	})
}

#[wasm_bindgen(js_name = readRoomsLinkPreview)]
pub async fn read_link_preview(
	base: &str,
	target: &str,
	refresh: bool,
	signal: AbortSignal,
) -> Result<Response, JsValue> {
	let address = Url::new_with_base("link-preview", base)?;
	let query = address.search_params();
	query.set("url", target);
	if refresh {
		query.set("refresh", "1");
	}
	get(&address.href(), &signal).await.map_err(|unread| match unread {
		Unread::Redirected => js_sys::Error::new("the server redirected the read").into(),
		Unread::Failed(cause) => cause,
	})
}
