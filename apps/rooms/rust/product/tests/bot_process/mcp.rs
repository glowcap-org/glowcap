//! Keep a single MCP client connected as the serving agent changes audiences.
use rooms_testing::child_process::Process;
use serde_json::{Value, json};
use std::{
	io::{BufRead, BufReader, Write},
	path::Path,
	process::{Command, Stdio},
	sync::mpsc,
	time::Duration,
};

pub struct Client {
	process: Process,
	replies: mpsc::Receiver<Value>,
	id: u64,
}

impl Client {
	pub fn start(root: &Path, file: &Path) -> Self {
		let mut command = Command::new(env!("CARGO_BIN_EXE_rooms-bot"));
		command
			.env("GLOWCAP_ROOMS_TURN_BOT", root)
			.env("GLOWCAP_ROOMS_TURN_FILE", file);
		Self::spawn(command)
	}

	/// A conversation agent's server, which takes its conversation from its
	/// environment.
	pub fn start_in(root: &Path, file: &Path, conversation: &str) -> Self {
		let mut command = Command::new(env!("CARGO_BIN_EXE_rooms-bot"));
		command
			.env("GLOWCAP_ROOMS_TURN_BOT", root)
			.env("GLOWCAP_ROOMS_TURN_FILE", file)
			.env("GLOWCAP_ROOMS_TURN_CONVERSATION", conversation);
		Self::spawn(command)
	}

	/// A conversation agent's server armed at the bot fault `fault`.
	pub fn start_in_at(root: &Path, file: &Path, conversation: &str, fault: &str) -> Self {
		let mut command = Command::new(env!("CARGO_BIN_EXE_rooms-bot"));
		command
			.env("GLOWCAP_ROOMS_TURN_BOT", root)
			.env("GLOWCAP_ROOMS_TURN_FILE", file)
			.env("GLOWCAP_ROOMS_TURN_CONVERSATION", conversation)
			.env("GLOWCAP_ROOMS_BOT_FAULT", fault);
		Self::spawn(command)
	}

	/// An ACP agent that passes no environment to its MCP children starts the
	/// server with only the variables its registration carries. The server
	/// runs in the directory `elsewhere`, not the turn's. Only the dynamic
	/// loader's path survives the scrub, so the binary can start.
	pub fn start_acp(root: &Path, file: &Path, elsewhere: &Path) -> Self {
		std::fs::create_dir_all(elsewhere).unwrap();
		let mut command = Command::new(env!("CARGO_BIN_EXE_rooms-bot"));
		command
			.env_clear()
			.current_dir(elsewhere)
			.envs(std::env::var_os("LD_LIBRARY_PATH").map(|path| ("LD_LIBRARY_PATH", path)))
			.env("GLOWCAP_ROOMS_TURN_BOT", root)
			.env("GLOWCAP_ROOMS_TURN_FILE", file)
			.env("GLOWCAP_ROOMS_TURN_HOME", root.join("home"));
		Self::spawn(command)
	}

	fn spawn(mut command: Command) -> Self {
		let child = command
			.arg("mcp")
			.stdin(Stdio::piped())
			.stdout(Stdio::piped())
			.spawn()
			.unwrap();
		let mut process = Process::new(child, "Rooms MCP");
		let stdout = process.child.stdout.take().unwrap();
		let (send, replies) = mpsc::channel();
		let pump = std::thread::spawn(move || {
			for line in BufReader::new(stdout).lines() {
				if send.send(serde_json::from_str(&line.unwrap()).unwrap()).is_err() {
					break;
				}
			}
		});
		let mut client = Self {
			process: process.pumped_by(pump),
			replies,
			id: 0,
		};
		let hello = client.request(
			"initialize",
			json!({"protocolVersion":"2025-06-18","clientInfo":{"name":"rooms","version":"1"},"capabilities":{}}),
		);
		assert_eq!(hello["capabilities"]["tools"]["listChanged"], true);
		client.write(json!({"jsonrpc":"2.0","method":"notifications/initialized"}));
		client
	}

	fn write(&mut self, request: Value) {
		writeln!(self.process.child.stdin.as_mut().unwrap(), "{request}").unwrap();
	}

	/// Send bytes as they are, with no framing added.
	pub fn write_raw(&mut self, bytes: &[u8]) {
		let stdin = self.process.child.stdin.as_mut().unwrap();
		stdin.write_all(bytes).unwrap();
		stdin.flush().unwrap();
	}

	/// The next line the server wrote, whatever it is.
	pub fn next_line(&self) -> Value {
		self.next()
	}

	fn next(&self) -> Value {
		self.replies.recv_timeout(Duration::from_secs(5)).unwrap()
	}

	pub fn changed(&self) {
		assert_eq!(self.next()["method"], "notifications/tools/list_changed");
	}

	pub fn request(&mut self, method: &str, params: Value) -> Value {
		let id = self.send(method, params);
		self.result(id)
	}

	/// Send a request and answer its id, without waiting for its reply.
	pub fn send(&mut self, method: &str, params: Value) -> u64 {
		self.id += 1;
		self.write(json!({"jsonrpc":"2.0","id":self.id,"method":method,"params":params}));
		self.id
	}

	/// Send a notification, which gets no reply.
	pub fn notify(&mut self, method: &str, params: Value) {
		self.write(json!({"jsonrpc":"2.0","method":method,"params":params}));
	}

	/// The result of the request `id`, which is the next reply the server
	/// writes.
	pub fn result(&self, id: u64) -> Value {
		loop {
			let line = self.next();
			if line["method"] == "notifications/tools/list_changed" {
				continue;
			}
			assert_eq!(line["id"], id, "{line}");
			assert!(line.get("result").is_some(), "{line}");
			return line["result"].clone();
		}
	}

	pub fn finish(mut self) {
		drop(self.process.child.stdin.take());
		assert!(self.process.wait().success());
	}
}
