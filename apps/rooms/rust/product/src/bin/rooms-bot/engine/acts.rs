//! Acts: the lines of the agent's thread that stop its turn, answer its
//! question, or change its settings. An act names the object it is aimed at
//! by the public link of the turn's agent line, which every member of the
//! room reads, so it names no object the sender was not already shown.
//!
//! This file decides whether an act is allowed and what call of the object
//! it comes to. The call itself is taken as any reader's call is, by
//! `calls.rs`: there is one Stop, one answer, and one setting change. An act
//! that is not allowed, or names nothing the bot has open, posts nothing and
//! is logged with its reason.
//!
//! An act's body is JSON. A `stop` has none. A `set` is the setting and its
//! value, as the agent's session shows them: `{"id": "...", "value": ...}`.
//! An `answer` names the step of the turn that asks, which every reader's
//! copy numbers, and the answer: `{"entry": 8, "answer": {"choice": 0,
//! "text": ""}}`.
use super::{Env, feed::Slot};
use crate::bot::{
	classify::ActLine,
	harness::Asking,
	record::STOP,
	rooms::{Called, ConversationId, Handle, Rooms},
};
use rooms_application::{
	live::{
		hosting::{Call, CallId, ObjectId, ShareId},
		transcript::{self, Answer, EntryId},
	},
	room::act::Verb,
	word::Word,
};
use serde::Deserialize;
use std::{cell::RefCell, collections::VecDeque};
use tokio::sync::Notify;

/// The most acts that wait for the loop that takes them. Past it, an act is
/// dropped and logged: the agent's askers can say it again.
const MAX_WAITING: usize = 64;

/// An act and where it was said.
pub struct Heard {
	pub conversation: ConversationId,
	pub line: ActLine,
}

/// The acts read and not yet taken, oldest first.
#[derive(Default)]
pub struct Acts {
	waiting: RefCell<VecDeque<Heard>>,
	news: Notify,
}

impl Acts {
	/// Keep `heard` for [`Acts::next`], unless too many wait.
	pub fn hear(&self, heard: Heard) -> bool {
		let mut waiting = self.waiting.borrow_mut();
		if waiting.len() >= MAX_WAITING {
			return false;
		}
		waiting.push_back(heard);
		drop(waiting);
		self.news.notify_one();
		true
	}

	/// The oldest act read, once one waits.
	pub async fn next(&self) -> Heard {
		loop {
			if let Some(heard) = self.waiting.borrow_mut().pop_front() {
				return heard;
			}
			self.news.notified().await;
		}
	}
}

/// Why an act is not taken. The log says it in these words and nothing the
/// sender wrote.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Why {
	/// The act names a share the bot keeps private, which a member should
	/// never have been shown.
	Leaked,
	/// The act names no turn this bot has open, whether it never named one
	/// or the turn ended.
	Closed,
	/// The turn belongs to another conversation.
	Elsewhere,
	/// Only a member whose line asked the turn may stop it or answer for it.
	NotAsker,
	/// An approval is the operator's, whatever a member says.
	Approval,
	/// The step it names asks nothing that still waits.
	Unasked,
	/// The body is not the one the verb takes.
	Body,
	/// The conversation's agent session is not shown, so it has no settings.
	NoThread,
	/// The act's link cannot name the session view that is currently held.
	RetiredThread,
}

impl Why {
	pub const fn text(self) -> &'static str {
		match self {
			Self::Leaked => "it names a private share of the bot, which should be rotated",
			Self::Closed => "it names no turn the bot has open",
			Self::Elsewhere => "it names a turn of another conversation",
			Self::NotAsker => "its sender is not one who asked the turn",
			Self::Approval => "approvals are answered by the operator's controls",
			Self::Unasked => "it names no step of the turn that waits for an answer",
			Self::Body => "its body is not the one its verb takes",
			Self::NoThread => "the conversation's agent session is not shown",
			Self::RetiredThread => "it names a session view that is no longer current",
		}
	}
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Answering {
	entry: u32,
	answer: Answer,
}

/// The call of a live object that `heard` comes to, or the reason it is not
/// taken. The log names the reason.
pub fn call<R: Rooms>(env: &Env<'_, R>, heard: &Heard) -> Result<Called, Why> {
	let act = &heard.line.act;
	if env.private_links.borrow().contains(act.on()) {
		return Err(Why::Leaked);
	}
	if act.verb() == Verb::Set {
		return setting(env, heard);
	}
	let feed = env
		.feeds
		.borrow()
		.values()
		.find_map(|slot| match slot {
			Slot::Feed(feed) if feed.link().link() == act.on() => Some(feed.clone()),
			_ => None,
		})
		.ok_or(Why::Closed)?;
	if !feed.acts_in(&heard.conversation) {
		return Err(Why::Elsewhere);
	}
	if !feed.asked_by(heard.line.asker()) {
		return Err(Why::NotAsker);
	}
	let (handle, control, verb, body) = match act.verb() {
		Verb::Stop => (feed.handle(), STOP, transcript::STOP, Vec::new()),
		Verb::Answer => {
			let answering: Answering = serde_json::from_slice(act.body()).map_err(|_| Why::Body)?;
			let (control, asking) = feed.waiting_on(EntryId(answering.entry)).ok_or(Why::Unasked)?;
			if asking != Asking::Question {
				return Err(Why::Approval);
			}
			let body = serde_json::to_vec(&answering.answer).map_err(|_| Why::Body)?;
			(feed.handle(), control, transcript::ANSWER, body)
		}
		Verb::Set => return Err(Why::Body),
	};
	let verb = Word::new(verb).ok_or(Why::Body)?;
	Ok(Called {
		handle,
		call: Call {
			id: CallId(0),
			share: ShareId(0),
			object: ObjectId(0),
			control,
			verb,
			body,
		},
	})
}

/// The change of a setting that `heard` asks of the conversation's agent
/// session.
fn setting<R: Rooms>(env: &Env<'_, R>, heard: &Heard) -> Result<Called, Why> {
	let link = heard.line.act.on();
	let (handle, control, standing) = env
		.shown_threads
		.setting(&heard.conversation, heard.line.scope.as_ref(), link)
		.ok_or(Why::NoThread)?;
	if !standing && !env.minted.names(link, handle) {
		return Err(Why::RetiredThread);
	}
	let verb = Word::new(rooms_application::agents::thread::SET).ok_or(Why::Body)?;
	Ok(Called {
		handle,
		call: Call {
			id: CallId(0),
			share: ShareId(0),
			object: ObjectId(0),
			control,
			verb,
			body: heard.line.act.body().to_vec(),
		},
	})
}

/// Recent transcript links that also name the standing view that listed them.
/// Each published standing watch belongs to its own view for that view's lifetime.
#[derive(Default)]
pub struct Minted(RefCell<VecDeque<(String, Handle)>>);

/// How many links are kept.
pub(super) const MAX_MINTED: usize = 1024;

impl Minted {
	pub fn record(&self, link: &str, handle: Handle) {
		let mut kept = self.0.borrow_mut();
		if kept.iter().any(|(minted, view)| minted == link && *view == handle) {
			return;
		}
		if kept.len() >= MAX_MINTED {
			kept.pop_front();
		}
		kept.push_back((link.to_owned(), handle));
	}

	pub fn names(&self, link: &str, handle: Handle) -> bool {
		self.0
			.borrow()
			.iter()
			.any(|(minted, view)| minted == link && *view == handle)
	}
}

/// Log why `heard` is not taken, or what became of the call it came to.
pub fn log<R: Rooms>(env: &Env<'_, R>, conversation: &ConversationId, outcome: Result<(), &str>) {
	if let Err(reason) = outcome {
		env.store
			.log(&format!("an act in {conversation} did nothing: {reason}"));
	}
}

/// Log that `heard` is ignored, and why.
pub fn ignored<R: Rooms>(env: &Env<'_, R>, heard: &Heard, why: Why) {
	env.store
		.log(&format!("an act in {} was ignored: {}", heard.conversation, why.text()));
}
