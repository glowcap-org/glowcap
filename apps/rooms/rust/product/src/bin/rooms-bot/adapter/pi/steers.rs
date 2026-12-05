//! How prompts reach Pi. Each prompt goes in as Pi's `steer`, which starts
//! work when Pi is idle and queues behind the work under way otherwise. A
//! queued steer is taken when Pi inserts it, as prompt delivery asks, so
//! the plug follows Pi's queue by the text Pi gave each steer:
//! `queue_update` names a steer's text as Pi queues it, a user message with
//! that text inserts it, and `clear_queue` answers with the texts it took
//! back. That text is the prompt's own unless Pi expanded a command or an
//! extension rewrote it.
//!
//! The plug gives Pi one prompt at a time and waits for its answer, because
//! Pi checks whether it is working only after it reads a prompt, so two
//! prompts written together could each start work. Pi answers no prompt
//! it held back while an extension handled its settling and that then
//! failed, so the session waits on that prompt until Pi exits.
use super::{command, withdrawn};
use crate::bot::{
	adapter::plug::{Event, Out, Stop},
	harness::{
		acp::rpc::Refusal,
		lines::{self, str_at},
	},
};
use serde_json::{Value, json};
use std::collections::VecDeque;

#[derive(Default)]
pub struct Steers {
	/// The steers Pi gave back, in its queue's order, which go in again
	/// before those held.
	back: VecDeque<Steer>,
	/// The prompts not yet given to Pi, in the order sent.
	held: VecDeque<Steer>,
	/// The steer Pi has not answered, with the id it was sent under and how
	/// many times Pi had settled when it went.
	sent: Option<(String, Steer, u64)>,
	/// The steers Pi queued and has not inserted, in the order queued.
	queued: Vec<Steer>,
	/// Pi's queue as it last named it, and the text it last added.
	queue: Vec<String>,
	added: Option<String>,
	/// How many prompts started work whose user message Pi has not yet
	/// reported.
	starting: usize,
	/// How many `clear_queue` commands Pi has not answered.
	clearing: usize,
	stopping: Stopping,
	/// Whether Pi is working, from the prompt that started the work until
	/// Pi settles.
	working: bool,
	/// How many times Pi has settled.
	settles: u64,
}

struct Steer {
	token: u64,
	text: String,
	/// The text Pi gave this steer when it queued it.
	queued_as: Option<String>,
}

impl Steer {
	fn is(&self, text: &str) -> bool {
		self.queued_as.as_deref() == Some(text)
	}
}

/// What stops Pi's work.
#[derive(Clone, Copy, Default, PartialEq)]
enum Stopping {
	#[default]
	Nothing,
	/// A cancel, after which each steer Pi gives back starts the next work.
	Cancel,
	/// A close, which refuses every steer Pi has not inserted.
	Close,
}

impl Steers {
	/// Pi began work, which an extension can start too.
	pub fn began(&mut self) {
		self.working = true;
	}

	pub fn prompt(&mut self, token: u64, text: &str) -> Out {
		self.held.push_back(Steer {
			token,
			text: text.to_owned(),
			queued_as: None,
		});
		self.next()
	}

	/// Pi answered the prompt sent under `id`, or refused it. A prompt that
	/// started work, or that an extension took for itself, is inserted. A
	/// steer queued while the work stops, or after the work it joined may
	/// have settled, is taken back at once, and work a prompt starts while
	/// the session closes stops too. None when `id` names no prompt.
	pub fn answered(&mut self, id: &str, data: &Value, refusal: Option<Refusal>) -> Option<Out> {
		let (_, mut steer, settles) = self.sent.take_if(|(sent, ..)| sent == id)?;
		let token = steer.token;
		let mut out = match (refusal, str_at(data, "/disposition")) {
			(Some(refusal), _) => Out::events([Event::Refused(token, refusal)]),
			(None, Some("queued")) => {
				steer.queued_as = Some(self.added.take().unwrap_or_else(|| steer.text.clone()));
				self.queued.push(steer);
				match self.stopping {
					Stopping::Nothing if settles == self.settles => Out::default(),
					_ => self.clear(),
				}
			}
			(None, Some("handled")) if self.working => Out::events([Event::Taken(token)]),
			(None, Some("handled")) => Out::events([Event::Taken(token), Event::Idle(Stop::EndTurn)]),
			(None, _) => {
				self.working = true;
				self.starting += 1;
				let stop = (self.stopping == Stopping::Close).then(|| command("abort", "abort"));
				Out {
					events: vec![Event::Taken(token)],
					lines: stop.into_iter().collect(),
				}
			}
		};
		out.extend(self.next());
		Some(out)
	}

	/// Pi named its queue.
	pub fn listed(&mut self, line: &Value) {
		let steering = line.get("steering").and_then(Value::as_array).into_iter().flatten();
		let queue: Vec<String> = steering.filter_map(Value::as_str).map(str::to_owned).collect();
		if queue.len() > self.queue.len() {
			self.added = queue.last().cloned();
		}
		self.queue = queue;
	}

	/// Pi took back the steers its answer to `clear_queue` names. Each goes
	/// in again once Pi settles, or, while the session closes, is refused.
	/// One Pi had already drawn into its work is still reported inserted.
	pub fn cleared(&mut self, data: &Value) -> Out {
		self.clearing = self.clearing.saturating_sub(1);
		let texts = data.get("steering").and_then(Value::as_array).into_iter().flatten();
		for text in texts.filter_map(Value::as_str) {
			if let Some(at) = self.queued.iter().position(|steer| steer.is(text)) {
				self.back.push_back(self.queued.remove(at));
			}
		}
		self.next()
	}

	/// Pi inserted a user message: the prompt that started work, or the
	/// queued steer Pi gave that text. Any other is a message an extension
	/// sent.
	pub fn inserted(&mut self, line: &Value) -> Out {
		if str_at(line, "/message/role") != Some("user") {
			return Out::default();
		}
		if self.starting > 0 {
			self.starting -= 1;
			return Out::default();
		}
		let content = line.pointer("/message/content");
		let text = match content {
			Some(Value::String(text)) => text.clone(),
			content => lines::texts(content.and_then(Value::as_array).into_iter().flatten()),
		};
		let steer = match self.queued.iter().position(|steer| steer.is(&text)) {
			Some(at) => Some(self.queued.remove(at)),
			// Pi drew it into its work before a `clear_queue` named it.
			None => (self.back.iter().position(|steer| steer.is(&text))).and_then(|at| self.back.remove(at)),
		};
		Out::events(steer.map(|steer| Event::Taken(steer.token)))
	}

	/// Pi began a message too long to read. A steer's text is bounded under
	/// the line limit, so this is never a steer, and while a prompt that
	/// started work is unreported it is taken as that prompt's message. The
	/// guess is safe: had it been another message, the starting prompt's own
	/// arrives with nothing starting and takes a queued steer only by having
	/// its text, which nothing queued shares unless the same text was sent
	/// twice.
	pub fn skipped_start(&mut self) {
		self.starting = self.starting.saturating_sub(1);
	}

	/// Pi settled. Pi reports every steer it drew into its work before it
	/// settles, so one still queued waits in Pi's queue, which the plug
	/// takes back to give again. A take-back Pi has not answered was written
	/// after each steer queued, so it gives them back.
	pub fn settled(&mut self) -> Out {
		self.settles += 1;
		self.working = false;
		self.starting = 0;
		if self.stopping == Stopping::Cancel {
			self.stopping = Stopping::Nothing;
		}
		let mut out = if self.queued.is_empty() || self.clearing > 0 {
			Out::default()
		} else {
			self.clear()
		};
		out.extend(self.next());
		out
	}

	/// Pi's abort leaves its queued steers in place but starts no work with
	/// them, so the plug takes them back first. Work that is not under way
	/// never settles, and a prompt Pi has not answered starts work the
	/// cancel did not reach.
	pub fn cancel(&mut self) -> Out {
		if self.stopping == Stopping::Nothing && self.working {
			self.stopping = Stopping::Cancel;
		}
		let mut out = self.clear();
		out.lines.push(command("abort", "abort"));
		out
	}

	/// The work stops and Pi's queue is taken back. Each steer Pi has not
	/// inserted once it settles is refused, and a prompt Pi has not
	/// answered settles as Pi answers it.
	pub fn close(&mut self) -> Out {
		self.stopping = Stopping::Close;
		let mut out = self.clear();
		out.lines.push(command("abort", "abort"));
		out.extend(self.next());
		out
	}

	fn clear(&mut self) -> Out {
		self.clearing += 1;
		Out::lines([command("clear", "clear_queue")])
	}

	/// What goes in once Pi has answered every prompt and every take-back:
	/// the next steer held, or one given back once Pi settled, or, once a
	/// closing session's work settled, a refusal of each steer Pi did not
	/// insert. A steer given back while Pi works may yet be drawn into it.
	fn next(&mut self) -> Out {
		if self.sent.is_some() || self.clearing > 0 {
			return Out::default();
		}
		match self.stopping {
			Stopping::Close if !self.working => {
				let unsent = self
					.back
					.drain(..)
					.chain(self.held.drain(..))
					.chain(self.queued.drain(..));
				Out::events(unsent.map(|steer| Event::Refused(steer.token, withdrawn())))
			}
			Stopping::Close | Stopping::Cancel => Out::default(),
			Stopping::Nothing if self.working && !self.back.is_empty() => Out::default(),
			Stopping::Nothing => {
				let Some(steer) = self.back.pop_front().or_else(|| self.held.pop_front()) else {
					return Out::default();
				};
				let id = format!("prompt-{}", steer.token);
				let line = json!({"id": id, "type": "prompt", "message": steer.text, "streamingBehavior": "steer"});
				self.sent = Some((id, steer, self.settles));
				Out::lines([lines::line(&line)])
			}
		}
	}
}
