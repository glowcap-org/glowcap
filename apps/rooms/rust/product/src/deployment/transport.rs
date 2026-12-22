//! Host requests travel only through the private console directory. The
//! directory container sees the bounded operator protocol under view/.
use super::*;
use rooms_application::server::operations::operator::deployment::Request;
use std::{
	io::{Read, Write},
	os::unix::net::{UnixDatagram, UnixListener, UnixStream},
};

pub(super) fn control(root: &Path, body: Option<&str>) -> Result<Value> {
	let view = root.join("console/view");
	if let Some(body) = body {
		Request::parse(body).ok_or("invalid deployment request")?;
		#[cfg(unix)]
		{
			let socket = std::os::unix::net::UnixDatagram::unbound()?;
			socket.set_nonblocking(true)?;
			socket.send_to(body.as_bytes(), view.join("request.sock"))?;
			return Ok(json!({"ok":true,"summary":"Request sent. Check --status for the outcome."}));
		}
		#[cfg(not(unix))]
		return Err("deployment requests require a Unix host".into());
	}
	let bytes = rooms_platform::storage::read(
		&view.join("status.json"),
		rooms_application::server::operations::operator::deployment::MAX_VIEW,
	)?
	.ok_or("no controller report")?;
	Ok(serde_json::from_slice(&bytes)?)
}

const MAX_PLAN: u64 = 16 * 1024;
const MAX_REPLY: u64 = 4 * 1024 * 1024;
fn receive<T: serde::de::DeserializeOwned>(stream: &UnixStream, limit: u64) -> Result<T> {
	let mut bytes = Vec::new();
	stream.take(limit + 1).read_to_end(&mut bytes)?;
	if bytes.len() as u64 > limit {
		return Err("controller message too large".into());
	}
	Ok(serde_json::from_slice(&bytes)?)
}
pub(super) fn submit(console: &Path, plan: &Plan) -> Result<Value> {
	let mut stream =
		UnixStream::connect(console.join("host.sock")).map_err(|_| "deployment controller busy or unavailable")?;
	// A busy controller must never run a request after the client gave up
	// waiting for admission. Send no instruction until the controller is ready.
	stream.set_read_timeout(Some(Duration::from_secs(5)))?;
	let mut ready = [0];
	stream
		.read_exact(&mut ready)
		.map_err(|_| "controller busy. Check --status before retrying")?;
	if ready != [1] {
		return Err("unexpected controller protocol".into());
	}
	stream.set_read_timeout(None)?;
	stream.write_all(&serde_json::to_vec(plan)?)?;
	stream.shutdown(std::net::Shutdown::Write)?;
	receive(&stream, MAX_REPLY).map_err(|_| "controller reply interrupted. Inspect --status before retrying".into())
}
pub(super) fn accept(listener: &UnixListener) -> Result<(UnixStream, Plan)> {
	let (mut stream, _) = listener.accept()?;
	let timeout = Some(Duration::from_secs(5));
	stream.set_read_timeout(timeout)?;
	stream.set_write_timeout(timeout)?;
	stream.write_all(&[1])?;
	let plan = receive(&stream, MAX_PLAN)?;
	Ok((stream, plan))
}
pub(super) fn reply(stream: UnixStream, result: &Value) {
	if serde_json::to_writer(&stream, result).is_err() {
		eprintln!("Host client disconnected. The controller retained the repair outcome.");
	}
}
pub(super) fn bind(console: &Path) -> Result<(UnixListener, UnixDatagram)> {
	use std::os::unix::fs::{FileTypeExt, PermissionsExt};
	let host = console.join("host.sock");
	let public = console.join("view/request.sock");
	for path in [&host, &public] {
		if let Ok(meta) = path.symlink_metadata() {
			if !meta.file_type().is_socket() {
				return Err("unexpected file at deployment socket".into());
			}
			std::fs::remove_file(path)?;
		}
	}
	let listener = UnixListener::bind(host)?;
	let socket = UnixDatagram::bind(&public)?;
	socket.set_nonblocking(true)?;
	std::fs::set_permissions(public, std::fs::Permissions::from_mode(0o622))?;
	Ok((listener, socket))
}
pub(super) enum Wake {
	Host,
	Operator,
	Refresh,
}
pub(super) fn wait(
	root: &Path,
	socket: &std::os::unix::net::UnixDatagram,
	listener: &UnixListener,
	deadline: std::time::Instant,
) -> Result<Wake> {
	use nix::poll::{PollFd, PollFlags, PollTimeout, poll};
	use std::os::fd::AsFd;
	// The controller is idle here. All session runtimes have been closed.
	#[cfg(target_os = "linux")]
	let events = {
		use nix::sys::inotify::{AddWatchFlags as Flags, InitFlags, Inotify};
		Inotify::init(InitFlags::IN_NONBLOCK | InitFlags::IN_CLOEXEC)
			.ok()
			.filter(|events| {
				events
					.add_watch(root, Flags::IN_CLOSE_WRITE | Flags::IN_MOVED_TO | Flags::IN_DELETE)
					.is_ok()
			})
	};
	let host_fd = PollFd::new(listener.as_fd(), PollFlags::POLLIN);
	let socket_fd = PollFd::new(socket.as_fd(), PollFlags::POLLIN);
	#[cfg(not(target_os = "linux"))]
	let mut fds = {
		let _ = root;
		[socket_fd, host_fd]
	};
	#[cfg(target_os = "linux")]
	let mut fds = vec![socket_fd, host_fd];
	#[cfg(target_os = "linux")]
	if let Some(watch) = &events {
		fds.push(PollFd::new(watch.as_fd(), PollFlags::POLLIN));
	}
	loop {
		let left = deadline.saturating_duration_since(std::time::Instant::now());
		if left.is_zero() || poll(&mut fds, PollTimeout::try_from(left)?)? == 0 {
			return Ok(Wake::Refresh);
		}
		#[cfg(target_os = "linux")]
		if let Some(watch) = &events
			&& fds[2].any() == Some(true)
			&& watch
				.read_events()?
				.iter()
				.any(|event| event.name.as_deref() == Some(std::ffi::OsStr::new("baseline.json")))
		{
			return Ok(Wake::Refresh);
		}
		if fds[1].any() == Some(true) {
			return Ok(Wake::Host);
		}
		if fds[0].any() == Some(true) {
			return Ok(Wake::Operator);
		}
	}
}
