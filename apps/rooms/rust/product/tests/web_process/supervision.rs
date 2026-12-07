//! Attachment borrows a running directory. Takeover acquires its kept state.
use super::*;
#[path = "../session_rig/link_secret.rs"]
mod link_secret;
use rooms_testing::scratch::Scratch;

#[tokio::test(flavor = "current_thread")]
async fn web_attaches_by_local_address_and_takes_over_the_same_kept_directory() {
	tokio::time::timeout(Duration::from_secs(20), async {
		let state = Scratch::create("web-supervision");
		let server = std::env::var_os("GLOWCAP_ROOMS_SERVER_TEST_BIN")
			.unwrap_or_else(|| env!("CARGO_BIN_EXE_rooms-server").into());
		let mut command = Command::new(server);
		for (key, _) in std::env::vars_os() {
			if key.to_string_lossy().starts_with("GLOWCAP_ROOMS_") {
				command.env_remove(key);
			}
		}
		if std::env::var_os("GLOWCAP_ROOMS_SERVER_TEST_BIN").is_some() {
			command.env_remove("LD_LIBRARY_PATH").env_remove("DYLD_LIBRARY_PATH");
		}
		command.as_std_mut().process_group(0);
		command
			.args([
				"--transport=tcp",
				"--port=0",
				"--announce-host=127.0.0.2",
				"--capabilities=operator",
			])
			.arg(format!("--state={}", state.display()))
			.env("GLOWCAP_ROOMS_READY_FORMAT", "json")
			.stdout(Stdio::piped())
			.stderr(Stdio::inherit())
			.kill_on_drop(true);
		let mut external = Web::spawn(command);
		let mut output = BufReader::new(external.child.stdout.take().unwrap()).lines();
		let ready = output.next_line().await.unwrap().unwrap();
		let ready: serde_json::Value =
			serde_json::from_str(ready.strip_prefix("ROOMS-SERVER-READY ").unwrap()).unwrap();
		let locator = ready["location"].as_str().unwrap();
		let port = ready["local_endpoint"]["port"].as_u64().unwrap() as u16;
		let operator = std::fs::read(state.join("operator")).unwrap();
		let identity = std::fs::read(state.join("rooms.json")).unwrap();
		let web_command = || {
			let mut options = Web::options(0);
			options.remove("capabilities");
			options.insert("port", port.to_string());
			let mut command = Web::command_with(options);
			command
				.args(["--capabilities=operator", "--announce-host=127.0.0.2"])
				.arg(format!("--state={}", state.display()));
			command
		};
		let mut web = Web::spawn(web_command());
		web.ready().await;
		assert_same_endpoint(&web.status("locator").await, locator);
		web.reach().await;
		// Cross a periodic probe. The announced IP has no listener.
		tokio::time::sleep(Duration::from_millis(2200)).await;
		assert_same_endpoint(&web.status("locator").await, locator);
		web.stop().await;
		assert!(
			external.child.try_wait().unwrap().is_none(),
			"attachment does not own the external process"
		);
		let mut web = Web::spawn(web_command());
		web.ready().await;
		external.stop().await;
		// Only the supervisor can replace the now-reaped directory listener.
		loop {
			if TcpStream::connect(("127.0.0.1", port)).await.is_ok() {
				let reply = web.get("/locator").await;
				if reply.starts_with("HTTP/1.1 200") {
					break;
				}
			}
			tokio::time::sleep(Duration::from_millis(20)).await;
		}
		assert_same_endpoint(&web.status("locator").await, locator);
		web.reach().await;
		assert_eq!(std::fs::read(state.join("operator")).unwrap(), operator);
		assert_eq!(std::fs::read(state.join("rooms.json")).unwrap(), identity);
		web.stop().await;
	})
	.await
	.expect("external directory attachment and takeover deadline");
}

// Child readiness also carries profile hints. Attachment learns the public
// address from advertisedLocation; both must route to the exact same endpoint.
fn assert_same_endpoint(actual: &str, expected: &str) {
	let actual = glowcap::parse_locator(actual).unwrap();
	let expected = glowcap::parse_locator(expected).unwrap();
	assert_eq!(actual.transport, expected.transport);
	assert_eq!(actual.designator, expected.designator);
}

const RESTARTING_DIRECTORY: &str = r#"import json, os, pathlib, signal
signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
started = pathlib.Path(os.environ['GLOWCAP_ROOMS_TEST_FIXTURE'], 'first')
name = 'second' if started.exists() else 'first'
locator = f'ocapn://{name}.id'
line = f'ROOMS-OPERATOR {locator}/s/{name}-private-record'
print('ROOMS-SERVER-READY ' + json.dumps({'schema':'rooms-server/1', 'location':locator, 'capabilities':[line]}), flush=True)
print('private-trailing-output', flush=True)
if name == 'first':
    started.touch()
else:
    signal.sigwait({signal.SIGTERM})
"#;

/// A directory from before private startup can still send links to its
/// supervisor. The first announcement, a restart, and extra child stdout
/// all share the same retained log with the embedded session's banner.
#[tokio::test]
async fn private_startup_keeps_links_out_of_web_and_restarted_child_output() {
	use super::startup::Fixture;
	use std::fs;
	tokio::time::timeout(Duration::from_secs(20), async {
		let fixture = Fixture::new();
		let session = fixture.0.join("session");
		let script = fixture.script("directory", RESTARTING_DIRECTORY);
		let mut options = Web::options(0);
		options.insert("server", script.display().to_string());
		let mut command = Web::endpoint_command_with(options);
		fixture.env(&mut command);
		let path = fixture.0.join("log");
		let log = fs::File::create(&path).unwrap();
		command
			.env(rooms_services::announce::PRIVATE_STARTUP, "")
			.arg("--no-browser-assets")
			.arg("--session-transport=tcp")
			.arg(format!("--session-state={}", session.display()))
			.stdout(log.try_clone().unwrap())
			.stderr(log);
		let mut web = Web::spawn(command);
		loop {
			assert!(web.child.try_wait().unwrap().is_none(), "web stopped before readiness");
			let log = fs::read_to_string(&path).unwrap();
			if log.contains("rooms: ready") {
				web.port = log
					.lines()
					.find_map(|line| line.strip_prefix("ROOMS-WEB-LISTENING "))
					.unwrap()
					.parse()
					.unwrap();
				break;
			}
			tokio::time::sleep(Duration::from_millis(20)).await;
		}
		while !web.get("/locator").await.contains("ocapn://second.id") {
			tokio::time::sleep(Duration::from_millis(20)).await;
		}
		let links =
			["use.sturdyref", "management.sturdyref"].map(|file| fs::read_to_string(session.join(file)).unwrap());
		web.stop().await;
		let log = fs::read_to_string(path).unwrap();
		assert!(log.contains("open the page") && log.contains("restarting"));
		for line in [
			"first-private-record",
			"second-private-record",
			"private-trailing-output",
			"#attach=",
			"ROOMS-SESSION-",
		] {
			assert!(!log.contains(line), "a private announcement reached the retained log");
		}
		for link in links {
			link_secret::LinkSecret::of(&link).assert_absent(&log, "web startup and restart output");
		}
	})
	.await
	.expect("private startup and directory restart deadline");
}

/// At SIGTERM the owned directory still has an HTTP route, and the embedded
/// session has already released its custody and removed its readiness files.
#[tokio::test]
async fn directory_retirement_runs_after_the_shared_session_and_before_http_closes() {
	assert_ordered_web_shutdown(false).await;
}

#[tokio::test]
async fn readiness_removal_failure_does_not_keep_directory_or_http_serving() {
	assert_ordered_web_shutdown(true).await;
}

async fn assert_ordered_web_shutdown(block_readiness: bool) {
	use super::startup::Fixture;
	tokio::time::timeout(Duration::from_secs(15), async {
		let fixture = Fixture::new();
		let session = fixture.0.join("session");
		let script = fixture.script(
			"directory",
			r#"import http.client, json, os, pathlib, signal
signal.alarm(20)
signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
root = pathlib.Path(os.environ['GLOWCAP_ROOMS_TEST_FIXTURE'])
print('ROOMS-SERVER-READY ' + json.dumps({'schema':'rooms-server/1','location':'ocapn://fixture.id'}), flush=True)
signal.sigwait({signal.SIGTERM})
use_link = root / 'session' / 'use.sturdyref'
if (root / 'block-readiness').exists():
    assert use_link.is_dir(), 'the obstruction must remain through shutdown'
else:
    assert not use_link.exists(), 'shared session still owns its use readiness'
assert not (root / 'session' / 'management.sturdyref').exists(), 'management readiness was not cleared'
http = http.client.HTTPConnection('127.0.0.1', int((root / 'port').read_text()), timeout=2)
http.request('GET', '/page')
assert http.getresponse().status in (200, 204)
(root / 'directory-retired').touch()
"#,
		);
		let mut options = Web::options(0);
		options.insert("server", script.display().to_string());
		let mut command = Web::endpoint_command_with(options);
		fixture.env(&mut command);
		command
			.arg("--no-browser-assets")
			.arg("--session-transport=tcp")
			.arg(format!("--session-state={}", session.display()))
			.stderr(Stdio::piped());
		let mut web = Web::spawn(command);
		web.ready().await;
		let use_link = session.join("use.sturdyref");
		assert!(use_link.is_file() && session.join("management.sturdyref").is_file());
		std::fs::write(fixture.0.join("port"), web.port.to_string()).unwrap();
		if block_readiness {
			std::fs::write(fixture.0.join("block-readiness"), []).unwrap();
			std::fs::remove_file(&use_link).unwrap();
			std::fs::create_dir(&use_link).unwrap();
		}
		nix::sys::signal::kill(
			nix::unistd::Pid::from_raw(web.group),
			nix::sys::signal::Signal::SIGTERM,
		)
		.unwrap();
		let mut child_stderr = web.child.stderr.take().unwrap();
		let mut stderr = String::new();
		let (status, read) = tokio::join!(web.child.wait(), child_stderr.read_to_string(&mut stderr));
		read.unwrap();
		assert_eq!(status.unwrap().success(), !block_readiness, "{stderr}");
		if block_readiness {
			assert!(stderr.contains("readiness file removal"), "{stderr}");
		}
		assert!(fixture.0.join("directory-retired").is_file(), "{stderr}");
		assert!(TcpStream::connect(("127.0.0.1", web.port)).await.is_err());
	})
	.await
	.expect("ordered web shutdown deadline");
}

#[tokio::test]
async fn readiness_failure_during_session_startup_releases_web() {
	let state = Scratch::create("web-startup-readiness");
	let session = state.join("session");
	// The path is initially absent, then session assembly creates its archive
	// directory there. Neither readiness publication nor unlink can succeed.
	let archive = session.join("archive");
	let mut command = Web::endpoint_command(0);
	command
		.arg("--no-browser-assets")
		.arg("--session-transport=tcp")
		.arg(format!("--session-state={}", session.display()))
		.arg(format!("--session-readiness-file={}", archive.display()));
	let output = tokio::time::timeout(Duration::from_secs(10), command.output())
		.await
		.expect("web must finish failed startup despite the obstructed readiness path")
		.unwrap();
	assert!(!output.status.success());
	let stderr = String::from_utf8(output.stderr).unwrap();
	assert!(stderr.contains("cleanup also failed: readiness file removal"), "{stderr}");
	assert!(archive.is_dir());
	assert!(!session.join("management.sturdyref").exists());
}

#[tokio::test]
async fn malformed_directory_readiness_retires_the_shared_session_before_the_directory() {
	use super::startup::Fixture;
	tokio::time::timeout(Duration::from_secs(15), async {
		let fixture = Fixture::new();
		let script = fixture.script(
			"directory",
			r#"import os, pathlib, signal
signal.alarm(10)
signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
root = pathlib.Path(os.environ['GLOWCAP_ROOMS_TEST_FIXTURE'])
links = [root / 'session' / name for name in ['use.sturdyref', 'management.sturdyref']]
assert all(link.is_file() for link in links)
print('ROOMS-SERVER-READY {', flush=True)
signal.sigwait({signal.SIGTERM})
(root / 'session-at-directory-stop').write_text('live' if any(link.exists() for link in links) else 'retired')
"#,
		);
		let mut options = Web::options(0);
		options.insert("server", script.display().to_string());
		let mut command = Web::endpoint_command_with(options);
		fixture.env(&mut command);
		command
			.arg("--no-browser-assets")
			.arg("--session-transport=tcp")
			.arg(format!("--session-state={}", fixture.0.join("session").display()))
			.stderr(Stdio::piped());
		let output = command.output().await.unwrap();
		assert!(!output.status.success());
		let diagnostic = String::from_utf8(output.stderr).unwrap();
		assert!(
			diagnostic.contains("server readiness record is malformed"),
			"{diagnostic}"
		);
		assert!(!String::from_utf8(output.stdout).unwrap().contains("rooms: ready"));
		assert_eq!(
			std::fs::read_to_string(fixture.0.join("session-at-directory-stop")).unwrap(),
			"retired"
		);
	})
	.await
	.expect("failed directory startup shutdown deadline");
}
