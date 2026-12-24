//! Host requests travel only through the private console directory. The
//! directory container sees the bounded operator protocol under view/.
use super::*;
use rooms_application::server::operations::operator::deployment::Request;
use std::{
	io::{Read, Write},
	os::unix::net::{UnixDatagram, UnixListener, UnixStream},
};

pub(super) fn control(root: &Path, body: Option<&str>) -> Result<Value> {
	let progress = reset::Progress::read(root)?;
	if progress == reset::Progress::Interrupted {
		if body.is_some() {
			return Err(reset::INTERRUPTED.into());
		}
		let mut report = json!({"ok":true});
		progress.describe(&mut report);
		return Ok(report);
	}
	let view = root.join("console/view");
	let bytes = rooms_platform::storage::read(
		&view.join("status.json"),
		rooms_application::server::operations::operator::deployment::MAX_VIEW,
	)?;
	let report: Option<Value> = bytes.as_deref().map(serde_json::from_slice).transpose()?;
	if body.is_none()
		&& progress == reset::Progress::Rebuilding
		&& !report.as_ref().is_some_and(|r| r["rebuilding"] == true)
	{
		let mut report = json!({"ok":true});
		progress.describe(&mut report);
		return Ok(report);
	}
	if body.is_none() && report.is_none() && root.join("console/reset-id").try_exists()? {
		return Ok(
			json!({"ok":true,"reset":true,"rebuilding":false,"summary":"The last reset finished. Run configure to check the current deployment."}),
		);
	}
	let report = report.ok_or("No controller report yet. Run configure without --status for a fresh plan or start configure --watch for ongoing updates.")?;
	if !is_review(&report) {
		return Err("Unrecognized deployment review. Restart configure --watch with the installed version.".into());
	}
	let Some(input) = body else { return Ok(report) };
	let request = Request::parse(input).ok_or("invalid deployment request")?;
	if !request.allowed(&report) {
		return Err("The deployment changed before this was sent. Check the latest report.".into());
	}
	let socket = UnixDatagram::unbound()?;
	socket.set_nonblocking(true)?;
	socket.send_to(input.as_bytes(), view.join("request.sock"))?;
	Ok(json!({"ok":true,"summary":"Request sent. Check --status for the outcome."}))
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
pub(super) enum Scan<T> {
	Complete(T),
	Host(UnixStream),
}
/// Only the private host socket may preempt an observation. Never race
/// a writer or let a delegated caller starve the controller's own scan.
pub(super) async fn scan<T>(host: &UnixListener, read: impl Future<Output = Result<T>>) -> Result<Scan<T>> {
	let incoming = tokio::net::UnixListener::from_std(host.try_clone()?)?;
	tokio::select! {
		biased;
		incoming = incoming.accept() => Ok(Scan::Host(incoming?.0.into_std()?)),
		result = read => result.map(Scan::Complete),
	}
}
pub(super) fn accept(stream: UnixStream) -> Result<(UnixStream, HostRequest)> {
	receive_request(stream, MAX_PLAN, Duration::from_secs(5))
}
pub(super) fn receive_request<T: serde::de::DeserializeOwned>(
	mut stream: UnixStream,
	limit: u64,
	timeout: Duration,
) -> Result<(UnixStream, T)> {
	stream.set_nonblocking(false)?;
	stream.set_write_timeout(Some(timeout))?;
	stream.write_all(&[1])?;
	let plan = receive(&stream, limit, Some(timeout))?;
	Ok((stream, plan))
}
pub(super) fn reply(stream: UnixStream, result: &Value) {
	let mut output = std::io::BufWriter::new(stream);
	if serde_json::to_writer(&mut output, result).is_err() || output.flush().is_err() {
		eprintln!("Host client disconnected. Check deployment status before retrying.");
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
	listener.set_nonblocking(true)?;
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
	socket: &UnixDatagram,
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

#[cfg(test)]
mod tests {
	use super::*;
	use std::fs;
	#[tokio::test]
	async fn host_request_interrupts_a_stalled_read_before_sending_instructions() -> Result<()> {
		let dir = std::env::temp_dir().join(operation()?);
		fs::create_dir_all(dir.join("view"))?;
		let (listener, _) = bind(&dir)?;
		assert!(matches!(scan(&listener, async { Ok(7) }).await?, Scan::Complete(7)));
		let path = dir.join("host.sock");
		let client = std::thread::spawn(move || send(&path, &"register").unwrap());
		let scan = scan::<()>(&listener, std::future::pending());
		let Scan::Host(stream) = tokio::time::timeout(Duration::from_secs(2), scan).await?? else {
			panic!("stalled observation completed")
		};
		let (stream, request) = receive_request::<String>(stream, 128, Duration::from_secs(1))?;
		assert_eq!(request, "register");
		reply(stream, &json!({"ok":true}));
		assert_eq!(client.join().unwrap()["ok"], true);
		fs::remove_dir_all(dir)?;
		Ok(())
	}

	#[test]
	fn teardown_progress_survives_a_lost_reply() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		fs::create_dir_all(root.join("console/view"))?;
		fs::write(reset::pending(&root), "{}")?;
		fs::write(root.join("console/reset-id"), operation()?)?;
		assert_eq!(control(&root, None)?["summary"], reset::INTERRUPTED);
		fs::rename(reset::pending(&root), reset::rebuilding(&root))?;
		assert_eq!(control(&root, None)?["summary"], reset::REBUILD);
		let status = root.join("console/view/status.json");
		fs::write(&status, r#"{"converged":true}"#)?;
		assert_eq!(control(&root, None)?["converged"], false);
		fs::write(
			&status,
			json!({"format":REVIEW_FORMAT, "rebuilding":true, "conditions":{}}).to_string(),
		)?;
		assert!(control(&root, None)?["conditions"].is_object());
		reset::finish_rebuild(&root)?;
		assert!(!reset::rebuilding(&root).exists());
		assert_eq!(control(&root, None)?["rebuilding"], false);
		fs::remove_dir_all(root)?;
		Ok(())
	}
	#[test]
	fn only_a_current_offer_reaches_the_controller_socket() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		let req = Request {
			revision: operation()?,
			work: rooms_application::server::operations::operator::deployment::Action::Approve {
				node: "room/work".into(),
			},
		};
		let report = json!({"format":REVIEW_FORMAT,"target":{},"revision":req.revision,"active":null,"offers":{"room/work":true}});
		let view = root.join("console/view");
		fs::create_dir_all(&view)?;
		let requests = UnixDatagram::bind(view.join("request.sock"))?;
		requests.set_nonblocking(true)?;
		fs::write(view.join("status.json"), serde_json::to_vec(&report)?)?;
		let mut input = serde_json::to_value(&req)?;
		input["revision"] = json!(operation()?);
		assert!(transport::control(&root, Some(&input.to_string())).is_err());
		let mut buf = [0; MAX_REQUEST];
		assert_eq!(
			requests.recv(&mut buf).unwrap_err().kind(),
			std::io::ErrorKind::WouldBlock
		);
		transport::control(&root, Some(&serde_json::to_string(&req)?))?;
		let size = requests.recv(&mut buf)?;
		assert_eq!(
			Request::parse(std::str::from_utf8(&buf[..size])?).unwrap().revision,
			req.revision
		);

		fs::remove_dir_all(root)?;
		Ok(())
	}
}
