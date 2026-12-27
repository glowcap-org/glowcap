//! The deployment report a diagnostics or operator link reads, and the request
//! only an operator link sends. A read-only mount carries the status file and a request socket.
//! No Docker socket, deployment files or bot credentials enter the directory.
use glowcap::Argument;
use rooms_application::server::operations::operator::deployment::{MAX_VIEW, Request, is_review};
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
fn review(root: &std::path::Path) -> Result<Option<serde_json::Value>, String> {
	let Some(bytes) =
		storage::read(&root.join("view/status.json"), MAX_VIEW).map_err(|_| "deployment report unavailable")?
	else {
		return Ok(None);
	};
	let view = serde_json::from_slice(&bytes).map_err(|_| "invalid deployment report")?;
	if !is_review(&view) {
		return Err("Unrecognized deployment review. Check the host controller version.".into());
	}
	Ok(Some(view))
}

impl Console {
	pub(super) fn configured() -> Self {
		Self {
			root: std::env::var_os("GLOWCAP_ROOMS_DEPLOYMENT").map(PathBuf::from),
			cached: RefCell::default(),
		}
	}
	/// The latest report as JSON text, `null` when no controller publishes one.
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
		let value = serde_json::to_string(&review(root)?).map_err(|_| "invalid deployment report")?;
		*cached = Some((Instant::now(), value.clone()));
		Ok(value.into())
	}
	pub(super) fn request(&self, input: String) -> Result<Argument, String> {
		let root = self.root.as_ref().ok_or("deployment controller not configured")?;
		let request = Request::parse(&input).ok_or("invalid deployment request")?;
		// Polling may share a recent snapshot. An approval must consult the current file.
		let view = review(root)?.ok_or("missing report")?;
		if !request.allowed(&view) {
			return Err("The deployment changed before this was sent. Check the latest report.".into());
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

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_application::server::operations::operator::deployment::REVIEW_FORMAT;
	use serde_json::json;

	#[test]
	fn a_private_or_replaced_review_cannot_authorize_a_request() {
		let root = rooms_testing::scratch::Scratch::create("deployment-review");
		std::fs::create_dir(root.join("view")).unwrap();
		let path = root.join("view/status.json");
		let console = Console {
			root: Some(root.to_path_buf()),
			..Console::default()
		};
		let revision = "a".repeat(32);
		let mut view =
			json!({"format":REVIEW_FORMAT, "revision":revision, "target":{}, "offers":{"owner":true}, "active":null});
		std::fs::write(&path, view.to_string()).unwrap();
		assert!(console.snapshot().is_ok());
		view["revision"] = json!("b".repeat(32));
		std::fs::write(&path, view.to_string()).unwrap();
		let request = json!({"revision":revision,"work":{"action":"approve","node":"owner"}});
		assert!(matches!(console.request(request.to_string()), Err(reason) if reason.contains("deployment changed")));
		view["admissionDirectories"] = json!({});
		std::fs::write(&path, view.to_string()).unwrap();
		assert!(review(&root).is_err());
	}
}
