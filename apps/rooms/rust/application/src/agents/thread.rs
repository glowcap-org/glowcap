//! The thread kind: an agent's conversation with its harness across turns,
//! which the harness calls a session. It holds the harness's name, its
//! settings such as the model, how much of its context it uses, and the
//! commands it offers, each as the harness last reported it.
//!
//! Brief followers see the thread's harness, context, status, and room word.
//! Whole followers also get settings, commands, and turns. The control changes
//! one setting by name, and a whole follow shows it when its share includes
//! the control's word. A turn's
//! transcript links its thread, and the thread lists the turns it ran, newest
//! last, each as a link to its transcript and the place its ask came from.
//! The thread outlives each turn.
use crate::{
	fields::SafeInteger,
	live::{
		Control, Depth, Follow, Live, Numbers,
		plain::{self, JSON_COST, MAX_TITLE_BYTES, NotPlain},
	},
	room::place::ThreadWord,
	word::Word,
};
use alloc::{collections::BTreeSet, string::String, vec::Vec};
use serde::{Deserialize, Serialize};

mod turn;
pub use turn::{Asked, MAX_LINES, Turn};

#[cfg(test)]
mod tests;

/// The word a link names a thread by.
pub const KIND: &str = "thread";
/// The verb a reader calls a thread's control with to change one setting. It
/// takes a [`Set`] as JSON and answers nothing.
pub const SET: &str = "set";
/// The most settings a thread holds.
pub const MAX_SETTINGS: usize = 8;
/// The most values one setting offers.
pub const MAX_CHOICES: usize = 64;
/// The most commands a thread holds.
pub const MAX_COMMANDS: usize = 256;
/// The longest id or name of a setting, a value, a group, or a command.
pub const MAX_NAME_BYTES: usize = 64;
/// The longest description of a command.
pub const MAX_DESCRIPTION_BYTES: usize = 256;
/// The longest hint for what a command takes.
pub const MAX_HINT_BYTES: usize = 128;
/// The most turns a thread lists. A newer turn pushes out the oldest.
pub const MAX_TURNS: usize = 16;
/// The bytes each value around the names takes: quotes, keys, and numbers.
const FRAME_BYTES: usize = 64;
/// The bytes of a room thread's word.
const WORD_BYTES: usize = 32;
const CHOICE_BYTES: usize = JSON_COST * 3 * MAX_NAME_BYTES + FRAME_BYTES;
const SETTING_BYTES: usize = JSON_COST * 3 * MAX_NAME_BYTES + MAX_CHOICES * CHOICE_BYTES + FRAME_BYTES;
const COMMAND_BYTES: usize = JSON_COST * (MAX_NAME_BYTES + MAX_DESCRIPTION_BYTES + MAX_HINT_BYTES) + FRAME_BYTES;
/// The most bytes one send of a thread takes: a whole snapshot with every
/// bound full. A change is one part of it, which is less.
const MAX_SENT_BYTES: usize = JSON_COST * MAX_TITLE_BYTES
	+ MAX_SETTINGS * SETTING_BYTES
	+ MAX_COMMANDS * COMMAND_BYTES
	+ MAX_TURNS * turn::MAX_JSON_BYTES
	+ JSON_COST * WORD_BYTES
	+ 6 * FRAME_BYTES;
/// The most bytes one change takes. A change carries one of these parts,
/// so none passes them together.
const MAX_CHANGE_BYTES: usize = MAX_SETTINGS * SETTING_BYTES
	+ MAX_COMMANDS * COMMAND_BYTES
	+ turn::MAX_JSON_BYTES
	+ JSON_COST * WORD_BYTES
	+ FRAME_BYTES;

/// Why a thread refuses a change or a state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
	/// The thread ended, and an ended thread takes no further work.
	Ended,
	/// The change would end a thread with the word for one still open.
	Open,
	/// A name is not one line of plain text, or a description not plain lines.
	Text,
	/// A value is empty or past its own bound, or a list past its count.
	Size,
	/// Two settings share an id, or a setting's value is not one it offers.
	Setting,
	/// A command name contains a space or slash, or two commands share a name.
	Command,
	/// A control overlaps a transcript reference or the thread has ended.
	Control,
	/// The room thread word is not 32 lowercase hex characters.
	Word,
	/// A turn links no transcript, or one the thread already lists, or names
	/// one line twice or more lines than a turn holds.
	Turn,
	/// A turn's act link is malformed or has no posted line.
	ActLink,
}
impl From<NotPlain> for Refusal {
	fn from(not: NotPlain) -> Self {
		match not {
			NotPlain::Size => Self::Size,
			NotPlain::Text => Self::Text,
		}
	}
}
impl core::fmt::Display for Refusal {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::Ended => "the thread has ended",
			Self::Open => "a thread ends with how it ended",
			Self::Text => "a thread's names are one line of plain text, and its descriptions plain lines",
			Self::Size => "a value in the thread is empty or past its bound",
			Self::Setting => "a setting's id is its own, and its value one it offers",
			Self::Command => "command names are distinct and contain no spaces or slashes",
			Self::Control => "a thread control needs its own number and an open thread",
			Self::Word => "a thread's word is 32 lowercase hex characters",
			Self::Turn => "a thread lists each turn's transcript once",
			Self::ActLink => "a turn's act link must name the public share on its posted line",
		})
	}
}
impl core::error::Error for Refusal {}
impl From<Refusal> for String {
	fn from(refusal: Refusal) -> Self {
		alloc::format!("{refusal}")
	}
}

/// Whether the thread takes more work. Closed ends its view, lost means
/// its host went away, and reset means the provider confirmed its session
/// history was gone.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Status {
	Open,
	Closed,
	Lost,
	Reset,
}

/// One setting the harness offers, such as the model.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Setting {
	/// What the harness names it by, which a change names.
	pub id: String,
	/// What a person calls it.
	pub name: String,
	pub value: Value,
}

/// A setting's value and what it may become.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Value {
	/// One of the values it offers, by the id of the one it holds.
	Choice { current: String, choices: Vec<Choice> },
	/// On or off.
	Toggle(bool),
}

/// One value a setting offers.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Choice {
	pub value: String,
	pub name: String,
	/// The name of the group the harness lists it under, when it groups them.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub group: Option<String>,
}

/// One command the harness runs when a prompt starts with its name.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Command {
	pub name: String,
	pub description: String,
	/// What to write after the name, when the command takes text.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub hint: Option<String>,
}

/// How much of its context the harness uses, in tokens.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Context {
	pub used: u64,
	pub size: u64,
}

impl Context {
	fn check(self) -> Result<(), Refusal> {
		if [self.used, self.size]
			.into_iter()
			.all(|value| SafeInteger::<false>::new(value).is_some())
		{
			Ok(())
		} else {
			Err(Refusal::Size)
		}
	}
}

/// What a reader asks with [`SET`]: the setting's id and its new value.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Set {
	pub id: String,
	pub value: SetValue,
}

/// The value a [`Set`] gives: a choice's id or a toggle's state.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum SetValue {
	Choice(String),
	Toggle(bool),
}

/// One harness thread.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Thread {
	/// The harness's name, as a person calls it.
	harness: String,
	/// Changes affect the bot's shared agent session.
	#[serde(default, skip_serializing_if = "core::ops::Not::not")]
	shared_settings: bool,
	/// An installed direct route can request a session before its first turn.
	#[serde(default, skip_serializing_if = "core::ops::Not::not")]
	setup: bool,
	settings: Vec<Setting>,
	context: Option<Context>,
	commands: Vec<Command>,
	/// The turns it ran, newest last.
	turns: Vec<Turn>,
	status: Status,
	control: Option<Control>,
	/// The room thread word the thread answers in, which a reader's lines
	/// to it carry. None in a direct conversation, which is its own thread.
	word: Option<String>,
}

/// One change to a thread.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Change {
	/// Every setting and its value now.
	Settings(Vec<Setting>),
	Context(Option<Context>),
	/// Every command it offers now.
	Commands(Vec<Command>),
	/// A turn it runs, listed after the others, with where its ask came
	/// from. The oldest goes past [`MAX_TURNS`].
	Turn(Turn),
	/// The reference that changes a setting, or nothing when none can.
	Control(Option<Control>),
	/// The room thread word the thread answers in.
	Word(String),
	/// The thread ended. Its control goes with it. A repeated end preserves
	/// the first terminal status.
	End(Status),
}

impl Thread {
	/// An open thread of `harness` that reports nothing yet.
	pub fn new(harness: String, control: Option<Control>) -> Result<Self, Refusal> {
		let thread = Self {
			harness,
			shared_settings: false,
			setup: false,
			settings: Vec::new(),
			context: None,
			commands: Vec::new(),
			turns: Vec::new(),
			status: Status::Open,
			control,
			word: None,
		};
		thread.check()?;
		Ok(thread)
	}

	/// Set the scope of settings before publishing this thread.
	pub fn with_shared_settings(mut self, shared: bool) -> Self {
		self.shared_settings = shared;
		self
	}

	/// Offer setup without allocating a provider process.
	pub fn setup_offer(harness: String, control: Option<Control>) -> Result<Self, Refusal> {
		let mut thread = Self::new(harness, control)?;
		thread.setup = true;
		Ok(thread)
	}
	pub fn setup(&self) -> bool {
		self.setup
	}

	pub fn harness(&self) -> &str {
		&self.harness
	}
	pub fn settings(&self) -> &[Setting] {
		&self.settings
	}
	pub fn context(&self) -> Option<Context> {
		self.context
	}
	pub fn commands(&self) -> &[Command] {
		&self.commands
	}
	pub fn turns(&self) -> &[Turn] {
		&self.turns
	}
	pub fn status(&self) -> Status {
		self.status
	}
	pub fn control(&self) -> Option<&Control> {
		self.control.as_ref()
	}
	pub fn word(&self) -> Option<&str> {
		self.word.as_deref()
	}

	/// Whether `set` names a setting this thread holds and a value it takes.
	pub fn takes(&self, set: &Set) -> bool {
		let Some(setting) = self.settings.iter().find(|setting| setting.id == set.id) else {
			return false;
		};
		match (&setting.value, &set.value) {
			(Value::Choice { choices, .. }, SetValue::Choice(value)) => {
				choices.iter().any(|choice| choice.value == *value)
			}
			(Value::Toggle(_), SetValue::Toggle(_)) => true,
			_ => false,
		}
	}

	fn check(&self) -> Result<(), Refusal> {
		name(&self.harness, MAX_TITLE_BYTES)?;
		if self.setup
			&& (self.status != Status::Open
				|| self.word.is_some()
				|| !self.turns.is_empty()
				|| !self.settings.is_empty())
		{
			return Err(Refusal::Setting);
		}
		check_settings(&self.settings)?;
		check_commands(&self.commands)?;
		if let Some(context) = self.context {
			context.check()?;
		}
		if self.turns.len() > MAX_TURNS {
			return Err(Refusal::Size);
		}
		for (at, turn) in self.turns.iter().enumerate() {
			Self::check_turn(&self.turns[..at], turn)?;
		}
		if let Some(control) = &self.control
			&& (self.status != Status::Open || self.has_transcript(control.reference))
		{
			return Err(Refusal::Control);
		}
		if let Some(word) = &self.word {
			check_word(word)?;
		}
		Ok(())
	}

	fn has_transcript(&self, number: crate::live::Held) -> bool {
		self.turns.iter().any(|turn| turn.transcript.reference == number)
	}

	/// Whether `turn` links a transcript none of `before` does.
	fn check_turn(before: &[Turn], turn: &Turn) -> Result<(), Refusal> {
		let listed = before
			.iter()
			.any(|other| other.transcript.reference == turn.transcript.reference);
		if listed {
			return Err(Refusal::Turn);
		}
		turn.check()
	}

	/// Everything a change must meet. A thread needs no room for one, since
	/// each change replaces a part whole, and a turn past the bound pushes
	/// out the oldest.
	fn need(&self, change: &Change) -> Result<(), Refusal> {
		if self.status != Status::Open && !matches!(change, Change::End(Status::Closed | Status::Lost | Status::Reset))
		{
			return Err(Refusal::Ended);
		}
		match change {
			Change::Settings(settings) => check_settings(settings),
			Change::Context(context) => context.map_or(Ok(()), Context::check),
			Change::Commands(commands) => check_commands(commands),
			Change::Word(_) if self.setup => Err(Refusal::Word),
			Change::Word(word) => check_word(word),
			Change::Turn(turn) => {
				if self
					.control
					.as_ref()
					.is_some_and(|control| control.reference == turn.transcript.reference)
				{
					return Err(Refusal::Control);
				}
				Self::check_turn(&self.turns, turn)
			}
			Change::Control(Some(control)) if self.has_transcript(control.reference) => Err(Refusal::Control),
			Change::End(Status::Open) => Err(Refusal::Open),
			Change::Control(_) | Change::End(_) => Ok(()),
		}
	}

	fn apply_change(&mut self, change: Change) -> Result<(), Refusal> {
		self.need(&change)?;
		if matches!(change, Change::Settings(_) | Change::Turn(_) | Change::End(_)) {
			self.setup = false;
		}
		match change {
			Change::Settings(settings) => self.settings = settings,
			Change::Context(context) => self.context = context,
			Change::Commands(commands) => self.commands = commands,
			Change::Turn(turn) => {
				if self.turns.len() == MAX_TURNS {
					self.turns.remove(0);
				}
				self.turns.push(turn);
			}
			Change::Control(control) => self.control = control,
			Change::Word(word) => self.word = Some(word),
			Change::End(status) if self.status == Status::Open => {
				self.status = status;
				self.control = None;
			}
			Change::End(_) => {}
		}
		Ok(())
	}
}

/// Whether `word` spells a room thread word.
fn check_word(word: &str) -> Result<(), Refusal> {
	ThreadWord::new(word).map(|_| ()).map_err(|_| Refusal::Word)
}

/// A name: one line of plain text, from 1 byte to `max`.
fn name(text: &str, max: usize) -> Result<(), Refusal> {
	if text.trim().is_empty() {
		return Err(Refusal::Size);
	}
	Ok(plain::check(text, max)?)
}

/// Whether `settings` is a list a thread holds: within its count, each id
/// its own, and each value one its setting offers.
pub fn check_settings(settings: &[Setting]) -> Result<(), Refusal> {
	if settings.len() > MAX_SETTINGS {
		return Err(Refusal::Size);
	}
	for (at, setting) in settings.iter().enumerate() {
		setting.check()?;
		if settings[..at].iter().any(|before| before.id == setting.id) {
			return Err(Refusal::Setting);
		}
	}
	Ok(())
}

impl Setting {
	/// Whether a thread can hold this setting: each name within its bound,
	/// and its value one it offers.
	pub fn check(&self) -> Result<(), Refusal> {
		name(&self.id, MAX_NAME_BYTES)?;
		name(&self.name, MAX_NAME_BYTES)?;
		let Value::Choice { current, choices } = &self.value else {
			return Ok(());
		};
		if choices.len() > MAX_CHOICES {
			return Err(Refusal::Size);
		}
		for choice in choices {
			name(&choice.value, MAX_NAME_BYTES)?;
			name(&choice.name, MAX_NAME_BYTES)?;
			if let Some(group) = &choice.group {
				name(group, MAX_NAME_BYTES)?;
			}
		}
		if !choices.iter().any(|choice| choice.value == *current) {
			return Err(Refusal::Setting);
		}
		Ok(())
	}
}

/// Whether `commands` is a list a thread holds: within its count, each name
/// distinct and usable in a prompt, and each description and hint within its bound.
pub fn check_commands(commands: &[Command]) -> Result<(), Refusal> {
	if commands.len() > MAX_COMMANDS {
		return Err(Refusal::Size);
	}
	let mut names = BTreeSet::new();
	for command in commands {
		command.check()?;
		if !names.insert(command.name.as_str()) {
			return Err(Refusal::Command);
		}
	}
	Ok(())
}

fn check_command_name(text: &str) -> Result<(), Refusal> {
	name(text, MAX_NAME_BYTES)?;
	if text.contains(|c: char| c == '/' || c.is_whitespace()) {
		return Err(Refusal::Command);
	}
	Ok(())
}

/// The name of the agent's command a line to an agent opens with, or None
/// for a line that opens with none. A command is a slash, then a name with
/// no space or slash in it, within the bound a thread holds a command's name
/// to, then the end of the line or a space before what the command takes.
pub fn command_name(text: &str) -> Option<&str> {
	let rest = text.strip_prefix('/')?;
	let name = rest.split(char::is_whitespace).next()?;
	check_command_name(name).ok().map(|()| name)
}

impl Command {
	/// Whether a thread can hold this command: its name usable in a prompt,
	/// and its description and hint within their bounds.
	pub fn check(&self) -> Result<(), Refusal> {
		check_command_name(&self.name)?;
		plain::check_lines(&self.description, MAX_DESCRIPTION_BYTES)?;
		if let Some(hint) = &self.hint {
			plain::check(hint, MAX_HINT_BYTES)?;
		}
		Ok(())
	}
}

impl Live for Thread {
	const KIND: &'static str = KIND;
	const MAX_SENT_BYTES: usize = MAX_SENT_BYTES;
	const MAX_CHANGE_BYTES: usize = MAX_CHANGE_BYTES;
	type Change = Change;
	type Refusal = Refusal;

	fn check(&self) -> Result<(), Refusal> {
		Thread::check(self)
	}
	fn apply(&mut self, change: Change) -> Result<(), Refusal> {
		self.apply_change(change)
	}
	fn fit(&self, change: &Change) -> Result<Vec<Change>, Refusal> {
		self.need(change)?;
		Ok(Vec::new())
	}
	fn lost(&self) -> Option<Change> {
		(self.status == Status::Open).then_some(Change::End(Status::Lost))
	}
	fn child_kind(&self, number: crate::live::Held) -> Option<&Word> {
		self.turns
			.iter()
			.map(|turn| &turn.transcript)
			.find(|link| link.reference == number)
			.map(|link| &link.kind)
	}
	fn shown_reference(
		&self,
		share: &crate::live::Share,
		number: crate::live::Held,
	) -> Option<crate::live::ShownReference<'_>> {
		if let Some(control) = self.control.as_ref()
			&& control.reference == number
			&& share.controls.includes(&control.word)
		{
			return Some(crate::live::ShownReference::Control(&control.word));
		}
		self.child_kind(number).map(crate::live::ShownReference::Child)
	}
	fn changes_references(change: &Change) -> bool {
		matches!(change, Change::Turn(_) | Change::Control(_) | Change::End(_))
	}

	fn held(&self, out: &mut Numbers) {
		out.controls
			.extend(self.control.as_ref().map(|control| control.reference));
		out.linked
			.extend(self.turns.iter().map(|turn| turn.transcript.reference));
	}
	fn change_held(change: &Change, out: &mut Numbers) {
		match change {
			Change::Control(Some(control)) => out.controls.push(control.reference),
			Change::Turn(turn) => out.linked.push(turn.transcript.reference),
			Change::Control(None)
			| Change::Settings(_)
			| Change::Context(_)
			| Change::Commands(_)
			| Change::Word(_)
			| Change::End(_) => {}
		}
	}

	fn shown(&self, follow: &Follow) -> Self {
		if follow.depth == Depth::Brief {
			return Self {
				harness: self.harness.clone(),
				shared_settings: false,
				setup: false,
				settings: Vec::new(),
				context: self.context,
				commands: Vec::new(),
				turns: Vec::new(),
				status: self.status,
				control: None,
				word: self.word.clone(),
			};
		}
		Self {
			control: follow.share.control(&self.control),
			..self.clone()
		}
	}

	fn shown_change(&self, change: &Change, follow: &Follow, out: &mut Vec<Change>) {
		match (follow.depth, change) {
			(_, Change::End(_)) if self.status != Status::Open => {}
			(Depth::Brief, Change::Settings(_) | Change::Commands(_) | Change::Turn(_) | Change::Control(_)) => {}
			(_, Change::Control(control)) => {
				let shown = follow.share.control(control);
				if shown != follow.share.control(&self.control) {
					out.push(Change::Control(shown));
				}
			}
			_ => out.push(change.clone()),
		}
	}
}
