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

const MAX_PLAN: u64 = 2 * 1024 * 1024;
const MAX_REPLY: u64 = 4 * 1024 * 1024;
fn receive<T: serde::de::DeserializeOwned>(
	mut stream: &UnixStream,
	limit: u64,
	timeout: Option<Duration>,
) -> Result<T> {
	// A slow sender cannot extend the controller's deadline byte by byte.
	let deadline = timeout.map(|d| std::time::Instant::now() + d);
	let mut bytes = Vec::new();
	let mut buf = [0; 4096];
	loop {
		if let Some(end) = deadline {
			stream.set_read_timeout(Some(end.saturating_duration_since(std::time::Instant::now())))?;
		}
		let count = stream.read(&mut buf)?;
		if count == 0 {
			break;
		}
		if (bytes.len() + count) as u64 > limit {
			return Err("controller message too large".into());
		}
		bytes.extend_from_slice(&buf[..count]);
	}
	Ok(serde_json::from_slice(&bytes)?)
}

pub(super) fn submit(console: &Path, request: &HostRequest) -> Result<Value> {
	send(&console.join("host.sock"), request)
}
pub(super) fn send(path: &Path, plan: &impl serde::Serialize) -> Result<Value> {
	let mut stream = UnixStream::connect(path).map_err(|_| "deployment controller busy or unavailable")?;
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
	receive(&stream, MAX_REPLY, None)
		.map_err(|_| "controller reply interrupted. Inspect --status before retrying".into())
}
pub(super) fn accept(listener: &UnixListener) -> Result<(UnixStream, HostRequest)> {
	receive_request(listener, MAX_PLAN, Duration::from_secs(5))
}
pub(super) fn receive_request<T: serde::de::DeserializeOwned>(
	listener: &UnixListener,
	limit: u64,
	timeout: Duration,
) -> Result<(UnixStream, T)> {
	let (mut stream, _) = listener.accept()?;
	stream.set_write_timeout(Some(timeout))?;
	stream.write_all(&[1])?;
	let plan = receive(&stream, limit, Some(timeout))?;
	Ok((stream, plan))
}
pub(super) fn reply(stream: UnixStream, result: &Value) {
	let mut output = std::io::BufWriter::new(stream);
	if serde_json::to_writer(&mut output, result).is_err() || output.flush().is_err() {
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
	Admission(usize),
	Host,
	Operator,
	Refresh,
}
pub(super) fn wait(
	root: &Path,
	socket: &std::os::unix::net::UnixDatagram,
	listener: &UnixListener,
	grants: &[admission::Listener],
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
	let mut fds = vec![socket_fd, host_fd];
	fds.extend(grants.iter().map(|g| PollFd::new(g.socket.as_fd(), PollFlags::POLLIN)));
	#[cfg(target_os = "linux")]
	if let Some(watch) = &events {
		fds.push(PollFd::new(watch.as_fd(), PollFlags::POLLIN));
	}
	#[cfg(not(target_os = "linux"))]
	let _ = root;
	loop {
		let left = deadline.saturating_duration_since(std::time::Instant::now());
		if left.is_zero() || poll(&mut fds, PollTimeout::try_from(left)?)? == 0 {
			return Ok(Wake::Refresh);
		}
		#[cfg(target_os = "linux")]
		if let Some(watch) = &events
			&& fds[2 + grants.len()].any() == Some(true)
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
		if let Some(index) = fds[2..2 + grants.len()].iter().position(|fd| fd.any() == Some(true)) {
			return Ok(Wake::Admission(index));
		}
	}
}
