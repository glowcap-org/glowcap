//! The labels a turn's entries carry, and the form each one's body takes.
//! One table names them, so a reader that learns a label learns it here.
use rooms_application::{
	live::transcript::{Body, Item, Voice},
	word::Word,
};

/// What an entry of a turn is. A reader draws an entry by its form, so a label
/// it has never seen still appears with the entry's title.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Label {
	/// What a person said to the agent.
	Asked,
	/// The agent's own prose. It is the only label whose body is part of the
	/// outline, so the words a page shows for a working turn are the agent's.
	Said,
	/// The agent's reasoning.
	Thought,
	/// A tool use that read a file.
	Read,
	/// A tool use that changed a file.
	Edit,
	/// A tool use that searched.
	Search,
	/// A tool use that ran a command.
	Run,
	/// A tool use that fetched an address or searched the web.
	Fetch,
	/// A task handed to a subagent, whose body links the subagent's
	/// transcript.
	Subagent,
	/// A task handed to a subagent whose steps stand beside the agent's
	/// own, as the task and the answer the subagent gave.
	Task,
	/// A command left running, whose body links its terminal.
	Command,
	/// A tool use of any other tool.
	Tool,
	/// The agent's checklist.
	Plan,
	/// A retry, a compaction, or a limit, in the bot's words.
	Notice,
	/// A line of the harness nothing else fits, as the harness wrote it.
	Raw,
	/// A question the agent asks the asker.
	Question,
	/// Leave the agent asks to do what the operator's ceiling does not
	/// already allow.
	Approval,
}

/// How a body is drawn.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Form {
	Text,
	Diff,
	List,
	Data,
	Exchange,
	/// A link to an object opened under the transcript.
	Child,
	/// A prompt that waits for a person's answer.
	Request,
}

impl Label {
	pub const ALL: [Self; 17] = [
		Self::Asked,
		Self::Said,
		Self::Thought,
		Self::Read,
		Self::Edit,
		Self::Search,
		Self::Run,
		Self::Fetch,
		Self::Subagent,
		Self::Task,
		Self::Command,
		Self::Tool,
		Self::Plan,
		Self::Notice,
		Self::Raw,
		Self::Question,
		Self::Approval,
	];

	/// The word an entry carries.
	pub const fn word(self) -> &'static str {
		match self {
			Self::Asked => "asked",
			Self::Said => "said",
			Self::Thought => "thought",
			Self::Read => "read",
			Self::Edit => "edit",
			Self::Search => "search",
			Self::Run => "run",
			Self::Fetch => "fetch",
			Self::Subagent => "subagent",
			Self::Task => "task",
			Self::Command => "command",
			Self::Tool => "tool",
			Self::Plan => "plan",
			Self::Notice => "notice",
			Self::Raw => "raw",
			Self::Question => "question",
			Self::Approval => "approval",
		}
	}

	pub const fn form(self) -> Form {
		match self {
			Self::Edit => Form::Diff,
			Self::Plan => Form::List,
			Self::Raw => Form::Data,
			Self::Command | Self::Subagent => Form::Child,
			Self::Question | Self::Approval => Form::Request,
			Self::Read | Self::Search | Self::Run | Self::Fetch | Self::Task | Self::Tool => Form::Exchange,
			Self::Asked | Self::Said | Self::Thought | Self::Notice => Form::Text,
		}
	}

	/// Whose words an entry of this label holds: a person's for what was
	/// said to the agent, and the agent's for the rest.
	pub const fn voice(self) -> Voice {
		match self {
			Self::Asked => Voice::Person,
			_ => Voice::Producer,
		}
	}

	/// Whether the body of an entry the agent itself wrote is part of the
	/// outline.
	pub const fn outlined(self) -> bool {
		matches!(self, Self::Said)
	}

	/// Where this label sits in [`Label::ALL`].
	pub const fn place(self) -> usize {
		self as usize
	}

	/// A body of this label's form that holds nothing. A link and a request
	/// have no such body.
	pub fn empty(self) -> Option<Body> {
		Some(match self.form() {
			Form::Text => Body::Text(String::new()),
			Form::Diff => Body::Diff {
				path: String::new(),
				patch: String::new(),
			},
			Form::List => Body::List(Vec::<Item>::new()),
			Form::Data => Body::Data(String::new()),
			Form::Exchange => exchange(String::new()),
			Form::Child | Form::Request => return None,
		})
	}
}

/// A tool use given `input`, before it answers.
pub fn exchange(input: String) -> Body {
	Body::Exchange {
		input,
		output: String::new(),
	}
}

/// Every label's word, checked once and held in the order of [`Label::ALL`],
/// so a label's place finds its word. A label whose word is not a word could
/// not be carried, so a record cannot be made without them.
pub struct Words(Vec<Word>);

impl Words {
	pub fn new() -> Option<Self> {
		Label::ALL
			.iter()
			.map(|label| Word::new(label.word()))
			.collect::<Option<Vec<_>>>()
			.map(Self)
	}
	pub fn of(&self, label: Label) -> &Word {
		&self.0[label.place()]
	}
}
