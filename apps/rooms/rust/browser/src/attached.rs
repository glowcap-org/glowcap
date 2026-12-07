//! One production managed workspace shares a continuously driven browser Host.
//! IndexedDB owns session authority. Transports and file displays stay here.
use rooms_runtime::Error as RuntimeError;
mod connections;
mod driver;
mod file_display;
mod managed;
mod observation;
mod peers;
mod relay;
mod uploads;
mod view;
use crate::{ice, platform::Platform, transport};
use glowcap::{Host, PendingWork, Runtime};
use rooms_runtime::cleanup::{self, failed};
use std::rc::Rc;
use wasm_bindgen::prelude::*;
type Result<T> = std::result::Result<T, RuntimeError>;
#[derive(Clone)]
struct TroubleReporter {
	callback: js_sys::Function,
	stopped: Rc<std::cell::Cell<bool>>,
}
impl TroubleReporter {
	fn report(&self, source: &str, reason: &RuntimeError) {
		if self.stopped.get() {
			return;
		}
		if self
			.callback
			.call2(&JsValue::UNDEFINED, &source.into(), &js_error(reason))
			.is_err()
		{
			web_sys::console::error_1(&"Rooms trouble reporter failed".into());
		}
	}
}

struct Environment {
	runtime: Rc<Runtime>,
	managed: Option<managed::Owner>,
	incoming: peers::Peers,
	platform: Platform,
	sources: rooms_glowcap::client::sources::Sources<Platform>,
	displays: rooms_application::files::receiving::Budget,
	ice: ice::Source,
	/// The relay this browser dials through and is reached at, if its page
	/// has a Rooms server.
	front: Option<transport::WebFront>,
	/// Keep the authenticated directory session available to saved recipes.
	_front_directory: Option<glowcap::Ref>,
	managed_signaling: Rc<managed::signaling::Routes>,
	trouble: TroubleReporter,
}
impl Environment {
	async fn enliven(&self, uri: &str) -> Result<glowcap::Ref> {
		self.runtime
			.host()
			.enliven(uri)
			.await
			.map_err(|error| self.unrouted(uri, error))
	}
	/// Enliven `uri`, a held capability's link, as a dial of the session that
	/// serves it (`rooms_glowcap::client::dial_session`). `timed_out` names
	/// the dial whose time ran out.
	async fn dial_session(&self, uri: &str, timed_out: &'static str) -> Result<glowcap::Ref> {
		rooms_glowcap::client::dial_session(&self.platform, timed_out, self.runtime.host().enliven(uri))
			.await
			.map_err(|error| match error {
				rooms_glowcap::client::Error::Binding(error) => self.unrouted(uri, *error),
				error => RuntimeError::from(error),
			})
	}
	/// How enlivening `uri` failed with `error`: on a page with no Rooms
	/// server, a link only a relay reaches says so.
	fn unrouted(&self, uri: &str, error: glowcap::Error) -> RuntimeError {
		if self.front.is_some() || error.cause() != glowcap::RouteFailure::TransportUnavailable.cause().with_fetch() {
			return RuntimeError::from(error);
		}
		match transport::requires_front(uri) {
			Ok(true) => transport::no_server(),
			Ok(false) => RuntimeError::from(error),
			Err(classification) => {
				self.trouble
					.report("Relay route classification", &RuntimeError::from(classification));
				RuntimeError::from(error)
			}
		}
	}

	async fn prepare(startup: &driver::Startup) -> Result<(Platform, managed::Prepared)> {
		let platform = Platform::new().map_err(RuntimeError::platform)?;
		let prepared = managed::Prepared::open(startup, platform.clone()).await?;
		Ok((platform, prepared))
	}
	async fn open(
		platform: Platform,
		prepared: managed::Prepared,
		trouble: TroubleReporter,
		admission: rooms_application::admission::Settings,
		front: Option<transport::WebFront>,
		existing: bool,
	) -> Result<Self> {
		let managed_signaling = Rc::new(managed::signaling::Routes::default());
		let routes = managed_signaling.clone();
		let ice = match &front {
			Some(front) => ice::Source::new(front.ice()),
			None => ice::Source::stun_default().map_err(RuntimeError::platform)?,
		};
		let host =
			Host::from_seed_with_options(prepared.seed(), rooms_glowcap::host_options()).map_err(RuntimeError::from)?;
		let runtime = match transport::open(
			&host,
			front.clone(),
			move |locator, origin| routes.select(locator, origin),
			ice.clone(),
		)
		.await
		{
			Ok(runtime) => Rc::new(runtime),
			Err(error) => {
				return Err(failed(
					error.into(),
					host.close(PendingWork::Cancel).await.map_err(RuntimeError::from),
				));
			}
		};
		// Restore over the front's sealed door before recovery can dial old
		// iroh recipes. The Host reuses an authenticated session for the same
		// key, so every saved capability still fetches its exact swiss number.
		// This is route advice. A missing door never blocks offline recovery.
		use rooms_glowcap::client::Deadline;
		let front_directory = if let Some(front) = front.as_ref().filter(|_| existing) {
			platform
				.within(rooms_application::web_front::ANSWER_TIMEOUT_MS.into(), async {
					let uri = crate::server_http::sealed_directory(front.locator()).await?;
					runtime.host().enliven(&uri).await.ok()
				})
				.await
				.flatten()
		} else {
			None
		};
		let mut environment = Self {
			runtime,
			managed: None,
			incoming: peers::Peers::start(),
			sources: rooms_glowcap::client::sources::Sources::new(platform.clone()),
			platform,
			displays: Default::default(),
			ice,
			front,
			_front_directory: front_directory,
			managed_signaling,
			trouble,
		};
		match managed::Owner::open(&environment, prepared, admission).await {
			Ok(owner) => environment.managed = Some(owner),
			Err(error) => return Err(failed(error, environment.close().await)),
		}
		Ok(environment)
	}
	async fn close(&self) -> Result<()> {
		if let Some(owner) = &self.managed {
			owner.close().await?;
		}
		let incoming = self.incoming.close().await;
		let (ice, runtime) = tokio::join!(self.ice.close(), self.runtime.close(PendingWork::Cancel));
		cleanup::combine(
			incoming,
			cleanup::combine(ice.map_err(RuntimeError::platform), runtime.map_err(RuntimeError::from)),
		)
	}
}
fn scalar(value: js_sys::JsString, maximum: usize) -> Result<String> {
	crate::js_text::scalar(&value, maximum).map_err(RuntimeError::invalid_by)
}
fn safe_integer(value: f64) -> Result<u64> {
	if !value.is_finite()
		|| !(0.0..=rooms_application::fields::MAX_SAFE_INTEGER as f64).contains(&value)
		|| value.fract() != 0.0
	{
		Err(RuntimeError::invalid(
			"Rooms revision is outside the safe integer range",
		))
	} else {
		Ok(value as u64)
	}
}
fn js_error(error: &RuntimeError) -> JsValue {
	crate::failure::js_error(error)
}
fn rejected(error: RuntimeError) -> js_sys::Promise {
	js_sys::Promise::reject(&js_error(&error))
}

fn command_input(
	operation: js_sys::JsString,
	name: js_sys::JsString,
	arguments: js_sys::Array,
) -> Result<(String, String, Vec<String>, usize)> {
	let operation = scalar(operation, 65_536)?;
	let name = scalar(name, 128)?;
	if arguments.length() as usize > rooms_application::session::command::MAX_ARGUMENTS {
		return Err(RuntimeError::invalid("Too many Rooms command arguments"));
	}
	let mut bytes = operation.len() + name.len();
	let mut values = Vec::with_capacity(arguments.length() as usize);
	for value in arguments.iter() {
		let value = value
			.dyn_into::<js_sys::JsString>()
			.map_err(|_| RuntimeError::invalid("Rooms command arguments must be strings"))?;
		let value = scalar(value, 65_536)?;
		bytes += value.len();
		if bytes > driver::MAX_BYTES {
			return Err(RuntimeError::invalid("Rooms command exceeds the retained input budget"));
		}
		values.push(value);
	}
	Ok((operation, name, values, bytes))
}
