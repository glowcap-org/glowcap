//! A read-only mount carries the status file and a request socket.
//! No Docker socket, deployment files or bot credentials enter the directory.
use glowcap::Argument;
use rooms_application::server::operations::operator::deployment::{Action, MAX_VIEW, Request};
use rooms_platform::storage;
use std::{
	cell::RefCell,
	path::PathBuf,
	time::{Duration, Instant},
};

#[derive(Default)]
pub(super) struct Console {
	root: Option<PathBuf>,
	cached: RefCell<Option<(Instant, String)>>,
}
impl Console {
	pub(super) fn configured() -> Self {
		Self {
			root: std::env::var_os("GLOWCAP_ROOMS_DEPLOYMENT").map(PathBuf::from),
			cached: RefCell::default(),
		}
	}
	pub(super) fn snapshot(&self) -> Result<Argument, String> {
		let Some(root) = &self.root else {
			return Ok("null".into());
		};
		let mut cached = self.cached.borrow_mut();
		if let Some((time, value)) = &*cached
			&& time.elapsed() < Duration::from_millis(500)
		{
			return Ok(value.clone().into());
		}
		let value = storage::read(&root.join("view/status.json"), MAX_VIEW)
			.map_err(|_| "deployment report unavailable")?
			.map(String::from_utf8)
			.transpose()
			.map_err(|_| "invalid deployment report")?
			.unwrap_or_else(|| "null".into());
		*cached = Some((Instant::now(), value.clone()));
		Ok(value.into())
	}
	pub(super) fn request(&self, input: String) -> Result<Argument, String> {
		let root = self.root.as_ref().ok_or("deployment controller not configured")?;
		let request = Request::parse(&input).ok_or("invalid deployment request")?;
		let current = self.snapshot()?;
		let view: serde_json::Value =
			serde_json::from_str(current.as_str().ok_or("missing report")?).map_err(|_| "invalid deployment report")?;
		let running = view["execution"]["state"] == "running";
		let allowed = match request.work {
			Action::Pause => running,
			Action::Cancel => {
				running
					|| matches!(
						view["execution"]["state"].as_str(),
						Some("paused" | "interrupted" | "blocked")
					)
			}
			Action::Resume => view["resumable"] == true,
			_ => view["accepting"] == true,
		};
		if view["revision"] != request.revision || !allowed {
			return Err("refresh the deployment plan first".into());
		}
		#[cfg(unix)]
		{
			let send = || -> std::io::Result<usize> {
				let socket = std::os::unix::net::UnixDatagram::unbound()?;
				socket.set_nonblocking(true)?;
				socket.send_to(input.as_bytes(), root.join("view/request.sock"))
			};
			send().map_err(|_| "deployment controller unavailable or busy")?;
			Ok(Argument::Void)
		}
		#[cfg(not(unix))]
		Err("deployment requests require a Unix host".into())
	}
}
