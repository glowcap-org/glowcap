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
		let child = Command::new(env!("CARGO_BIN_EXE_rooms-bot"))
			.arg("mcp")
			.env("GLOWCAP_ROOMS_TURN_BOT", root)
			.env("GLOWCAP_ROOMS_TURN_FILE", file)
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

	fn next(&self) -> Value {
		self.replies.recv_timeout(Duration::from_secs(5)).unwrap()
	}

	pub fn changed(&self) {
		assert_eq!(self.next()["method"], "notifications/tools/list_changed");
	}

	pub fn request(&mut self, method: &str, params: Value) -> Value {
		self.id += 1;
		self.write(json!({"jsonrpc":"2.0","id":self.id,"method":method,"params":params}));
		loop {
			let line = self.next();
			if line["method"] == "notifications/tools/list_changed" {
				continue;
			}
			assert_eq!(line["id"], self.id, "{line}");
			assert!(line.get("result").is_some(), "{line}");
			return line["result"].clone();
		}
	}

	pub fn finish(mut self) {
		drop(self.process.child.stdin.take());
		assert!(self.process.wait().success());
	}
}
