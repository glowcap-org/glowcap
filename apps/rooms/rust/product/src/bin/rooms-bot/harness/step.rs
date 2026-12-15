//! What an agent did, in words that fit any harness. An adapter classifies each
//! line of its harness's output into a step and keeps no state. A step never
//! says how to show the work: the turn's record words and shapes it.
use rooms_application::live::transcript::{Answer, Item};

/// One thing the agent did, and the tool use it did it inside of, when it was
/// a subagent's.
#[derive(Debug, PartialEq, Eq)]
pub struct Step {
	/// The key of the tool use whose subagent did this, or none for the agent
	/// the turn asked.
	pub within: Option<String>,
	pub act: Act,
}

impl Step {
	/// A step of the agent the turn asked.
	pub fn of(act: Act) -> Self {
		Self { within: None, act }
	}
	/// This step as the work of the subagent that the tool use `parent` began.
	/// A harness that names no parent leaves it the agent's own. The stand-in
	/// names parents this way, and an adapter's thread sets the field itself.
	#[cfg(any(test, feature = "test-support"))]
	pub fn within(self, parent: Option<&str>) -> Self {
		Self {
			within: parent.map(str::to_owned),
			..self
		}
	}
}

#[derive(Debug, PartialEq, Eq)]
pub enum Act {
	/// Prose the agent wrote. [`super::Harness::text_is_delta`] says whether it
	/// is more of what came before or a whole message.
	Prose(String),
	/// The agent's reasoning, which grows the same way prose does.
	Reasoning(String),
	/// A tool use began. Its end carries the same `key`.
	Begin { key: String, tool: Tool },
	/// A tool use ended, with the text it returned. `cut` says the harness
	/// kept less than the tool wrote, so `result` is not the whole output and
	/// the transcript shows the tool's body as trimmed. An edit keeps its
	/// diff, which is whole.
	End {
		key: String,
		failed: bool,
		result: String,
		cut: bool,
	},
	/// The agent's checklist as it now stands. When a tool use wrote it,
	/// `key` names that use, whose end holds nothing a reader needs, so the
	/// record pairs it and shows only the checklist.
	Plan { key: Option<String>, items: Vec<Item> },
	/// A line of the harness that nothing else fits, exactly as it wrote it,
	/// with the name the harness gives lines of its kind when it gives one.
	Raw { name: String, line: String },
	/// The harness waits for a person's answer to what it asks. `key` names
	/// the request until it settles.
	Ask { key: String, ask: Ask },
	/// The request `key` names settled, with the answer it was given, or none
	/// when it was declined, withdrawn, or cancelled.
	Settled { key: String, answer: Option<Answer> },
	/// The response no longer has a usable request ID and its send could
	/// not be confirmed.
	AnswerUnconfirmed { key: String },
	/// The bot's own wait for the asker. The harness never supplies this.
	QuestionStatus(QuestionStatus),
	/// Whether the bot is waiting to start this turn on an available agent.
	AgentAvailability { waiting: bool },
	/// The agent started again on a saved session and could not take back
	/// `value` of `setting`, both as the session names them, which a member
	/// chose earlier. The bot forgets that choice.
	Unrestored { setting: String, value: String },
}

#[derive(Debug, PartialEq, Eq)]
pub enum QuestionStatus {
	UnscopedInteractionCancelled,
	WaitingForAsker,
	AskerPresenceUnavailable,
	AskerReturned,
	AskerDidNotReturn,
	Expired,
}

/// What a harness asks a person. The answer picks one of `choices`, or is
/// written when `free_text` allows it.
#[derive(Debug, PartialEq, Eq)]
pub struct Ask {
	pub asking: Asking,
	pub prompt: String,
	pub choices: Vec<String>,
	pub free_text: bool,
}

/// Whose answer a request waits for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Asking {
	/// A question for the asker.
	Question,
	/// Leave to do what the operator's ceiling does not already allow.
	Approval,
}

/// What a tool use is, as a small closed set of the kinds a reader tells apart.
/// Any other tool keeps its name and its input as the harness wrote it.
#[derive(Debug, PartialEq, Eq)]
pub enum Tool {
	Read {
		path: String,
	},
	Edit {
		path: String,
		edit: Edit,
	},
	Search {
		pattern: String,
	},
	Run {
		command: String,
	},
	/// An address to fetch, or the query of a web search.
	Fetch {
		target: String,
	},
	/// A task handed to a subagent: the task in the agent's words, with the
	/// name of the subagent and a short summary of the task when the harness
	/// gives them.
	Agent {
		name: Option<String>,
		summary: Option<String>,
		task: String,
		/// Whether the harness names each step the subagent takes by this
		/// tool use, so the steps can stand in a transcript of their own.
		steps_named: bool,
	},
	Other {
		name: String,
		input: String,
	},
}

/// What an edit changed: the hunks of a unified diff.
#[derive(Debug, PartialEq, Eq)]
pub enum Edit {
	Patch { hunks: String },
}
