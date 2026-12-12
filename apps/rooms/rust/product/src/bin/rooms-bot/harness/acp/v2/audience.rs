//! Which work a Rooms turn can show or ask someone to answer when several
//! conversations use one ACP session.
use super::{Client, Open, Stage, Work};
use crate::bot::harness::{Act, Exchanged, QuestionStatus, Signal, Step, Thread, lines};
use serde_json::Value;

/// A provider can scope requests and work updates by supplying the
/// originating prompt's ACP messageId in this _meta field.
/// The provider must carry this from the work's origin, even if it runs late.
pub(super) const ORIGIN_PROMPT: &str = "/_meta/rooms.glowcap.dev:userMessageId";
const OFFERS_ORIGINS: &str = "/_meta/rooms.glowcap.dev:workOrigins";
pub(super) const NEEDS_ORIGINS: &str = "This ACP adapter does not declare Rooms work origins. Choose --session-scope conversation or use an adapter that attributes shared work.";

pub(super) fn offers_origins(initialized: &Value) -> bool {
	initialized.pointer(OFFERS_ORIGINS).and_then(Value::as_bool) == Some(true)
}

pub(super) fn project(
	open: &Open,
	work: &mut Work,
	params: &Value,
	update: &Value,
	foreground_only: bool,
) -> Vec<Signal> {
	if !work.separate_audiences {
		return work.read(params);
	}
	let origin = update.pointer(ORIGIN_PROMPT);
	let confirmed = origin.is_some_and(|id| confirmed_origin(open, id));
	if open.dropped || !open.joined_work() || origin.is_some() && !confirmed {
		work.quarantine(update);
		return Vec::new();
	}
	if confirmed && matches!(lines::str_at(update, "/sessionUpdate"), Some("plan_update" | "notice")) {
		return super::super::updates::signals(params);
	}
	if confirmed || work.known_update(update) || foreground_only && open.busy {
		return work.read(params);
	}
	Vec::new()
}

fn confirmed_origin(open: &Open, origin: &Value) -> bool {
	origin.as_str().is_some_and(|id| open.confirmed_prompt(id))
}

impl Client {
	/// Whether `session` is the open session or a subagent it announced. A
	/// subagent's own subagents are announced on its session, whose updates
	/// are not read, so they stay unknown.
	pub(super) fn owns(&self, session: &str) -> bool {
		self.session() == Some(session) || self.work.knows(session)
	}

	pub(in crate::bot::harness::acp) fn shared_audiences(&self) -> bool {
		self.work.separate_audiences
	}

	pub(in crate::bot::harness::acp) fn request_belongs_to_audience(
		&mut self,
		session: Option<&str>,
		params: &Value,
		tool: Option<&str>,
		out: &mut Exchanged,
	) -> bool {
		let root = session.is_some() && session == self.session();
		let prior_tool = (root || !self.shared_audiences()) && tool.is_some_and(|tool| self.work.prior_call(tool));
		let admitted = session.is_some_and(|session| self.owns(session)) && !self.settled() && !prior_tool;
		if !self.shared_audiences() {
			return admitted;
		}
		let Stage::Open(open) = &mut self.stage else {
			return false;
		};
		let origin = params.pointer(ORIGIN_PROMPT);
		// A shared root request needs either its original prompt's confirmed
		// message ID or a tool call announced in the current audience.
		let attributed = match origin {
			Some(origin) => confirmed_origin(open, origin),
			None => !root || tool.is_some_and(|id| self.work.active_call(id)),
		};
		if admitted && !open.dropped && open.joined_work() && attributed {
			return true;
		}
		if root && origin.is_none() && tool.is_none() {
			unscoped_interaction(open, out);
		}
		false
	}
}

/// A dialog can block insertion itself. Report the cancellation while
/// inserting or working, without publishing the request or its contents.
fn unscoped_interaction(open: &mut Open, out: &mut Exchanged) {
	if !open.dropped && (open.joined_work() || !open.inserting.is_empty()) && !open.warned_unscoped {
		open.warned_unscoped = true;
		out.signals.push(Signal::Step(Step::of(Act::QuestionStatus(
			QuestionStatus::UnscopedInteractionCancelled,
		))));
	}
}
