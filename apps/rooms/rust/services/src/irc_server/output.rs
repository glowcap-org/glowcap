use crate::irc::{WriteReceipt, socket::Writer};
use rooms_application::server::irc::{clients, protocol};
use std::{cell::RefCell, rc::Rc};
/// The most IRC lines one Rooms message is said in.
const CHAT_LINES: usize = 64;

#[derive(Clone)]
pub(super) struct Output {
	pub writer: Writer,
	pub server: String,
	pub nick: String,
	names: Rc<RefCell<clients::Names>>,
}
impl Output {
	pub fn new(writer: Writer, server: String, nick: &str) -> Result<Self, String> {
		Ok(Self {
			writer,
			server,
			nick: nick.into(),
			names: Rc::new(RefCell::new(clients::Names::new(nick)?)),
		})
	}
	pub fn project(&self, name: &str) -> Result<String, String> {
		self.names.borrow_mut().project(name).map_err(String::from)
	}
	pub fn original(&self, name: &str) -> String {
		self.names.borrow().original(name).into()
	}
	pub fn enqueue(&self, bytes: Vec<u8>) -> Result<WriteReceipt, String> {
		self.writer.enqueue(bytes, false).map_err(|e| e.reason)
	}
	pub async fn send(&self, command: &str, params: &[&str], prefix: Option<&str>) -> Result<(), String> {
		let bytes = protocol::encode_message(command, params, prefix).map_err(|e| e.to_string())?;
		self.enqueue(bytes)?.wait().await.map_err(|e| e.reason)
	}
	/// A channel's topic, or a notice when it cannot fit one IRC line.
	pub async fn topic(&self, channel: &str, topic: &str) -> Result<(), String> {
		self.topic_line("TOPIC", &[channel, topic], channel, topic).await
	}
	/// The answer to a `TOPIC` query (332). It carries the topic exactly, as
	/// the `TOPIC` line does, so a reply never reads differently from news.
	pub async fn topic_reply(&self, channel: &str, topic: &str) -> Result<(), String> {
		self.topic_line("332", &[&self.nick, channel, topic], channel, topic)
			.await
	}
	async fn topic_line(&self, command: &str, params: &[&str], channel: &str, topic: &str) -> Result<(), String> {
		match protocol::encode_message(command, params, Some(&self.server)) {
			Ok(bytes) => self.enqueue(bytes)?.wait().await.map_err(|e| e.reason),
			Err(protocol::Error::TooLong) => {
				self.notice(&format!(
					"{channel} has a {}-byte topic that cannot fit one IRC line",
					topic.len()
				))
				.await
			}
			Err(error) => Err(error.to_string()),
		}
	}
	pub async fn numeric(&self, command: &str, params: &[&str]) -> Result<(), String> {
		let (last, leading) = params.split_last().ok_or("numeric requires a recipient")?;
		let bytes = clients::explanation(command, leading, &self.server, last).map_err(|e| e.to_string())?;
		self.enqueue(bytes)?.wait().await.map_err(|e| e.reason)
	}
	pub fn notice_bytes(&self, text: &str) -> Result<Vec<u8>, String> {
		clients::explanation("NOTICE", &[&self.nick], &self.server, text).map_err(|e| e.to_string())
	}
	pub async fn notice(&self, text: &str) -> Result<(), String> {
		self.enqueue(self.notice_bytes(text)?)?
			.wait()
			.await
			.map_err(|e| e.reason)
	}
	/// Say the server took this client out of `channel`, and why.
	pub async fn removed(&self, channel: &str, reason: &str) -> Result<(), String> {
		let bytes =
			clients::explanation("KICK", &[channel, &self.nick], &self.server, reason).map_err(|e| e.to_string())?;
		self.enqueue(bytes)?.wait().await.map_err(|e| e.reason)
	}
	/// What one Rooms message says on IRC. Nothing a member writes ends the
	/// client: a line IRC cannot carry becomes a notice that says so, and so
	/// does a message of more than `CHAT_LINES` lines.
	pub fn chat_frames(&self, from: &str, text: &str, target: &str) -> Result<Vec<Vec<u8>>, String> {
		let lines = clients::chat_lines(text);
		if lines.len() > CHAT_LINES {
			let notice = format!("A {}-line message from {from} is too long for IRC", lines.len());
			return Ok(vec![self.notice_bytes(&notice)?]);
		}
		let prefix = clients::member_prefix(&self.project(from)?, &self.server);
		lines
			.into_iter()
			.map(
				|line| match protocol::encode_message("PRIVMSG", &[target, line], Some(&prefix)) {
					Ok(bytes) => Ok(bytes),
					Err(protocol::Error::TooLong) => self.notice_bytes(&format!(
						"A {}-byte message from {from} could not fit one IRC line",
						line.len()
					)),
					Err(protocol::Error::ForbiddenByte) => {
						self.notice_bytes(&format!("A message from {from} holds a character IRC cannot carry"))
					}
					Err(error) => Err(error.to_string()),
				},
			)
			.collect()
	}
	pub async fn chat(&self, from: &str, text: &str, target: &str) -> Result<(), String> {
		for frame in self.chat_frames(from, text, target)? {
			self.enqueue(frame)?.wait().await.map_err(|e| e.reason)?;
		}
		Ok(())
	}
}
