//! The verbs a harness runs during a turn. Each prints one JSON line and
//! exits. `actions` and `task-checkpoint` work on local records. Verbs that
//! reach the session attach with the bot directory's link under a fresh identity.
//! The verbs take no lease and can run while `serve` holds the directory.
//!
//! A verb takes its bot directory from [`TURN_BOT`] and its ledger id from
//! the turn file [`TURN_FILE`] names. A conversation agent takes its route
//! from [`TURN_CONVERSATION`]. A shared agent takes its route from that file
//! after proving the current turn's token. Outside a turn the operator can
//! list or cancel schedules by naming a bot directory and conversation.
//!
//! `say`, `send`, and a new `command` each take one place in the turn's
//! action budget first, whatever conversation they post to and whether a
//! `--dm` opens one, so one turn acts at most
//! [`MAX_ACTIONS_PER_TURN`](super::actions::MAX_ACTIONS_PER_TURN) times
//! however its agent is prompted.
mod background;
mod direct;
mod failure;
mod reminders;
mod tools;
pub use tools::{call_tool, catalog};
pub mod turn_file;
mod verbs;

use super::{
	actions,
	error::Error,
	fault,
	ledger::{Ledger, TurnId},
	link::Link,
	request::Request,
	rooms::{
		ConversationId, Scope,
		captp::{Dial, Live},
	},
	store, words,
};
use serde_json::Value;
use std::{
	future::Future,
	path::{Path, PathBuf},
	time::Duration,
};
use tokio::time::{Instant, timeout_at};

/// One verb a harness runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verb {
	Join,
	Say,
	Send,
	Workspace,
	Members,
	Command,
	Actions,
	TaskCheckpoint,
	Remind,
	Reminders,
	CancelReminder,
	Schedule,
	Background,
	Backgrounds,
	StopBackground,
}

impl Verb {
	/// The verbs, in the order the prompt shows them. A safe Claude run may
	/// run these and no other glowcap command.
	pub const ALL: [Self; 15] = [
		Self::Say,
		Self::Send,
		Self::Workspace,
		Self::Members,
		Self::Command,
		Self::Actions,
		Self::TaskCheckpoint,
		Self::Join,
		Self::Remind,
		Self::Reminders,
		Self::CancelReminder,
		Self::Schedule,
		Self::Background,
		Self::Backgrounds,
		Self::StopBackground,
	];

	/// Provider-independent discovery. A scheduled run starts with no tools.
	pub fn tools(
		kind: super::rooms::Kind,
		permission: super::harness::Permission,
		harness: &dyn super::harness::Harness,
	) -> turn_file::Tools {
		Self::ALL
			.into_iter()
			.filter(|verb| match verb {
				Self::Members => kind == super::rooms::Kind::Room,
				Self::Schedule => reminders::check_ins_offered(harness),
				Self::Background => background::offered(permission),
				_ => true,
			})
			.map(|verb| verb.name().to_owned())
			.collect()
	}

	/// The verb a request names, or none when it names no turn verb.
	pub fn named(name: &str) -> Option<Self> {
		Self::ALL.into_iter().find(|verb| verb.name() == name)
	}

	pub fn name(self) -> &'static str {
		match self {
			Self::Join => "join",
			Self::Say => "say",
			Self::Send => "send",
			Self::Workspace => "workspace",
			Self::Members => "members",
			Self::Command => "command",
			Self::Actions => "actions",
			Self::TaskCheckpoint => "task-checkpoint",
			Self::Remind => "remind",
			Self::Schedule => "schedule",
			Self::Reminders => "reminders",
			Self::CancelReminder => "cancel-reminder",
			Self::Background => "background",
			Self::Backgrounds => "backgrounds",
			Self::StopBackground => "stop-background",
		}
	}

	pub fn operator_schedule_control(self) -> bool {
		matches!(self, Self::Reminders | Self::CancelReminder)
	}

	/// The flags the verb reads.
	pub fn flags(self) -> &'static [&'static str] {
		match self {
			Self::Join => &["room"],
			Self::Say => verbs::SAY,
			Self::Send => verbs::SEND,
			Self::Workspace | Self::Members | Self::Actions | Self::Reminders => &[],
			Self::TaskCheckpoint => &["label", "handle", "revision", "text"],
			Self::Remind => &["id", "at", "in", "text", "every", "count"],
			Self::Schedule => &["id", "at", "in", "task", "every", "count"],
			Self::CancelReminder | Self::Backgrounds | Self::StopBackground => &["id"],
			Self::Background => &["id", "command"],
			Self::Command => verbs::COMMAND,
		}
	}
}

/// The bot directory of the turn a verb runs in.
pub const TURN_BOT: &str = "GLOWCAP_ROOMS_TURN_BOT";
/// The conversation of the turn a verb runs in.
pub const TURN_CONVERSATION: &str = "GLOWCAP_ROOMS_TURN_CONVERSATION";
pub use turn_file::TURN_FILE;
/// Every variable that carries a turn to a verb or an MCP server.
pub const TURN_ENVIRONMENT: [&str; 4] = [TURN_BOT, TURN_CONVERSATION, TURN_FILE, super::home::TURN_HOME];

/// The environment a harness process runs with so its verbs find the turn.
/// A shared agent's conversation comes from the turn file, so it has none
/// here. This is the one place these values are set.
pub fn turn_environment(
	bot: &Path,
	turn_file: &Path,
	home: &Path,
	conversation: Option<&str>,
) -> Vec<(std::ffi::OsString, std::ffi::OsString)> {
	let mut environment = vec![
		(TURN_BOT.into(), bot.into()),
		(TURN_FILE.into(), turn_file.into()),
		(super::home::TURN_HOME.into(), home.into()),
	];
	if let Some(conversation) = conversation {
		environment.push((TURN_CONVERSATION.into(), conversation.into()));
	}
	environment
}
/// How long a verb runs at most, from its own start: connecting, opening a
/// `--dm`, sending, waiting, and keeping all draw from this one budget, and a
/// verb that spends it prints what it knows and exits. It is below
/// [`CLAUDE_BASH_DEFAULT_MS`], so a verb that keeps its budget prints before
/// that harness ends it.
pub const VERB_BUDGET_MS: u64 = 100_000;
/// What a verb leaves of its budget for its last look at the session and its
/// printed answer: every step before the look stops this long before the end.
pub const SETTLE_TAIL_MS: u64 = 10_000;
/// What a verb leaves of the turn after its budget, for the agent to read the
/// answer and finish its reply.
pub const SEND_RESERVE_MS: u64 = 30_000;
/// The default foreground tool timeout the bot sets on every Claude run.
pub const CLAUDE_BASH_DEFAULT_MS: u64 = 120_000;

const _: () = assert!(SETTLE_TAIL_MS < VERB_BUDGET_MS);
const _: () = assert!(VERB_BUDGET_MS < CLAUDE_BASH_DEFAULT_MS);

/// A step of a verb that draws from its [`Budget`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Step {
	/// Dialing the session and attaching.
	Attach,
	/// Reaching the conversation `--dm` names.
	Open,
	/// The call to the session: preparing, sending, waiting, and keeping.
	Call,
	/// The one look at the session that settles an action the call left open.
	Look,
}

impl Step {
	/// Whether a test armed this step's budget as spent.
	fn spent(self) -> bool {
		use fault::Fail;
		fault::fails(match self {
			Self::Attach => Fail::SpentAttach,
			Self::Open => Fail::SpentOpen,
			Self::Call => Fail::SpentCall,
			Self::Look => Fail::SpentLook,
		})
	}
}

/// The one deadline of a verb. Every step but the look stops
/// [`SETTLE_TAIL_MS`] before it, and the look and the close stop at it.
#[derive(Clone, Copy, Debug)]
pub struct Budget {
	/// When the steps before the look stop.
	main_end: Instant,
	/// When the verb is spent.
	end: Instant,
	/// What the budget held at the start, in milliseconds.
	held_ms: u64,
}

impl Budget {
	/// The budget of a verb that starts now in a turn that ends at `ends`:
	/// [`VERB_BUDGET_MS`], and what the turn has left less
	/// [`SEND_RESERVE_MS`] when that is less.
	fn starting(ends: Option<std::time::SystemTime>) -> Self {
		let held_ms = match ends {
			None => VERB_BUDGET_MS,
			Some(ends) => ends
				.duration_since(std::time::SystemTime::now())
				.map_or(0, |left| left.as_millis() as u64)
				.saturating_sub(SEND_RESERVE_MS)
				.min(VERB_BUDGET_MS),
		};
		let end = Instant::now() + Duration::from_millis(held_ms);
		let main_end = end.checked_sub(Duration::from_millis(SETTLE_TAIL_MS)).unwrap_or(end);
		Self { main_end, end, held_ms }
	}

	/// Whether the budget held room for the tail and a step before it.
	pub fn roomy(&self) -> bool {
		self.held_ms > SETTLE_TAIL_MS
	}

	/// What the steps before the look have left, in milliseconds.
	pub fn main_ms(&self) -> u64 {
		self.main_end.saturating_duration_since(Instant::now()).as_millis() as u64
	}

	/// Run `work` as `step`, or none when the budget ends first. A test can arm
	/// a step as spent, and then `work` is never polled.
	pub async fn within<T>(&self, step: Step, work: impl Future<Output = T>) -> Option<T> {
		if step.spent() {
			return None;
		}
		let until = if step == Step::Look { self.end } else { self.main_end };
		timeout_at(until, work).await.ok()
	}

	/// Run `work` until the budget is spent, with no step to arm.
	pub async fn until_spent<T>(&self, work: impl Future<Output = T>) -> Option<T> {
		timeout_at(self.end, work).await.ok()
	}
}

/// How a verb reached its turn.
#[derive(Clone, Copy)]
pub enum Entry<'a> {
	/// The agent ran a shell command. It runs in the agent's own current
	/// directory and, for a shared agent, names its turn by route token.
	Command,
	/// The agent called an MCP tool. `listed` is the generation this server
	/// last listed during a live turn, if it has.
	Tool { listed: Option<&'a str> },
}

/// The turn a verb runs in.
pub struct Turn {
	pub bot: PathBuf,
	pub conversation: String,
	pub id: TurnId,
	/// Where the lines the turn sends belong.
	pub place: super::rooms::Spot,
	workdir: Option<PathBuf>,
	shared_route: Option<turn_file::Route>,
	private_scope: Option<super::rooms::Scope>,
	by_tool: bool,
	/// What this verb may spend, from its own start.
	pub budget: Budget,
}

impl Turn {
	/// The words every log line about this turn begins with.
	fn said(&self, what: &str) -> String {
		format!("a turn in conversation {} {what}", self.conversation)
	}

	/// Where a relative path in a verb resolves. A shell command runs in the
	/// agent's current directory, so its own is the agent's. A tool server
	/// starts where the client chose, so a tool resolves in the turn's
	/// working directory.
	fn base_directory(&self) -> Result<PathBuf, Error> {
		if self.by_tool {
			self.working_directory()
		} else {
			std::env::current_dir().map_err(Error::io("reading the working directory"))
		}
	}

	/// The directory the turn's harness runs in, which bounds what `send`
	/// may post.
	fn working_directory(&self) -> Result<PathBuf, Error> {
		Ok(match &self.workdir {
			Some(workdir) => workdir.clone(),
			None => store::work_dir(
				&store::directory(&self.bot)?,
				&store::data_stem(
					&ConversationId::new(self.conversation.as_str()),
					self.private_scope.as_ref(),
				),
			),
		})
	}

	/// The bot's log, which every verb of the turn writes to.
	pub fn journal(&self) -> Result<store::Log, Error> {
		Ok(store::Log::in_directory(&store::directory(&self.bot)?))
	}

	/// Write a line about this turn to the bot's log.
	pub fn log(&self, log: &store::Log, what: &str) {
		log.line(&self.said(what));
	}

	/// Write a line about this turn that must exist, or fail.
	pub fn try_log(&self, log: &store::Log, what: &str) -> std::io::Result<()> {
		log.try_line(&self.said(what))
	}

	/// The turn the bot named in this process's environment and turn file. Both
	/// are trusted: the agent runs with the bot's own rights, so a forged turn
	/// id can only mis-own a claim or note the agent itself writes. An action
	/// takes a place only in the budget its turn opened (`actions::spend`),
	/// and [`Turn::require_running`] checks the turn against the ledger before an open's
	/// note is written. A shared agent supplies the token of the turn that
	/// launched its command, since its next turn may have a different audience.
	fn current(request: &Request, verb: Verb, entry: Entry<'_>) -> Result<Self, Error> {
		let read = |name: &str| std::env::var_os(name).filter(|value| !value.is_empty());
		let routed = || {
			Error::Usage(format!(
				"bot action commands run only during a bot's turn, which sets {TURN_BOT}, writes the file {TURN_FILE} names, and sets {TURN_CONVERSATION} for a conversation agent"
			))
		};
		let (bot, current) = match entry {
			Entry::Command => {
				let bot = read(TURN_BOT).ok_or_else(routed)?;
				(bot, turn_file::Current::read()?.ok_or_else(routed)?)
			}
			Entry::Tool { listed } => tools::admitted(verb, listed)?,
		};
		let conversation = match &current.route {
			Some(route) => {
				if matches!(entry, Entry::Command) {
					if request.single("turn")? != Some(route.token.as_str()) {
						return Err(Error::Usage(
							"use the --turn token supplied for this turn of the shared agent session".into(),
						));
					}
					Self::require_serving(&store::directory(Path::new(&bot))?, &current)?;
				}
				route.conversation.clone()
			}
			None => read(TURN_CONVERSATION)
				.and_then(|value| value.into_string().ok())
				.ok_or_else(routed)?,
		};
		Ok(Self {
			bot: bot.into(),
			conversation,
			id: TurnId(current.id),
			place: current.place,
			budget: Budget::starting(current.deadline()),
			workdir: current.workdir,
			shared_route: current.route,
			private_scope: None,
			by_tool: matches!(entry, Entry::Tool { .. }),
		})
	}

	fn require_serving(root: &Path, current: &turn_file::Current) -> Result<(), Error> {
		if !current.serving(root)? {
			return Err(Error::Usage(
				"this shared agent turn's serving process has ended".into(),
			));
		}
		Ok(())
	}

	/// Before admitting an effect, prove that a shared turn still holds the
	/// route and serving incarnation the verb authenticated when it started.
	fn require_current_route(&self, root: &Path) -> Result<(), Error> {
		let Some(route) = &self.shared_route else {
			return Ok(());
		};
		let current = turn_file::Current::read()?;
		if let Some(current) = &current {
			Self::require_serving(root, current)?;
		}
		if current.is_some_and(|current| current.id == self.id.0 && current.route.as_ref() == Some(route)) {
			return Ok(());
		}
		Err(Error::Usage("this shared agent turn is no longer current".into()))
	}

	/// Refuse, before a place is taken or anything is sent, a verb that reaches
	/// the session in a turn with no room for its budget's tail.
	fn begin(&self) -> Result<(), Error> {
		if self.budget.roomy() {
			return Ok(());
		}
		Err(Error::Usage(
			"this turn has too little time left to reach the session: nothing was sent and no place was taken. Finish your answer"
				.into(),
		))
	}

	/// Refuse when the turn has ended, or received a saved Stop, which the
	/// ledger words as its own refusal.
	fn require_running(&self) -> Result<(), Error> {
		let root = store::directory(&self.bot)?;
		if self.accepts_actions(&root)? {
			return Ok(());
		}
		Err(Error::Usage(format!(
			"turn {} is not a running turn of conversation {}",
			self.id.0, self.conversation
		)))
	}

	fn accepts_actions(&self, root: &Path) -> Result<bool, Error> {
		self.require_current_route(root)?;
		Ok(Ledger::standing_in(root, self.id)?
			.accepting()?
			.is_some_and(|asked| asked.conversation.as_str() == self.conversation))
	}

	fn checkpoint_grant(&self, root: &Path, handle: Option<&str>) -> Result<String, Error> {
		self.require_current_route(root)?;
		if self.shared_route.is_none() && super::status::published(root)?.is_none() {
			return Err(Error::Usage(words::ONLY_WHILE_TURN.into()));
		}
		let asked = Ledger::standing_in(root, self.id)?
			.accepting()?
			.filter(|asked| asked.conversation.as_str() == self.conversation)
			.ok_or_else(|| Error::Usage(words::ONLY_WHILE_TURN.into()))?;
		if let Some(handle) = handle
			&& !asked.triggers.iter().any(|trigger| {
				trigger
					.text
					.split(|character: char| !character.is_ascii_alphanumeric() && character != '_')
					.any(|word| word == handle)
			}) {
			return Err(Error::Usage(
				"ask for the task by including its handle in this turn".into(),
			));
		}
		Link::load(root)?
			.map(|link| link.fingerprint())
			.ok_or_else(|| Error::Usage("a task checkpoint needs a bot serving with a Rooms link".into()))
	}

	/// Take one of the turn's action places, before anything reaches the
	/// session.
	fn spend(&self) -> Result<(), Error> {
		let root = store::directory(&self.bot)?;
		if !self.accepts_actions(&root)? {
			return Err(Error::Usage(words::ONLY_WHILE_TURN.into()));
		}
		actions::spend(&root, &ConversationId::new(self.conversation.as_str()), self.id)
	}
}

pub async fn run(verb: Verb, request: &Request) -> Result<(), Error> {
	if verb.operator_schedule_control() {
		let in_turn = TURN_ENVIRONMENT.iter().any(|name| std::env::var_os(name).is_some());
		if !request.state.as_os_str().is_empty() {
			if in_turn {
				return Err(Error::Usage(
					"a bot turn takes its directory and conversation from the turn".into(),
				));
			}
			println!("{}", reminders::operator(request, verb).await?);
			return Ok(());
		}
		if !in_turn {
			return Err(Error::Usage("outside a bot turn, pass --dir and --conversation".into()));
		}
	}
	let turn = Turn::current(request, verb, Entry::Command)?;
	println!("{}", perform(verb, request, turn).await?);
	Ok(())
}

async fn perform(verb: Verb, request: &Request, mut turn: Turn) -> Result<Value, Error> {
	let mut flags = verb.flags().to_vec();
	// Only a shell command names a shared agent's turn by its route token.
	if !turn.by_tool {
		flags.push("turn");
	}
	request.only(&flags)?;
	// A scheduled turn publishes one receipt-backed final answer. Interactive
	// actions could escape its original route or repeat after an interruption.
	let (scheduled, private) = Ledger::turn_scopes_in(&store::directory(&turn.bot)?, turn.id, &turn.conversation)?;
	turn.private_scope = private;
	if scheduled.is_some() {
		return Err(Error::Usage(
			"A scheduled turn can return an answer to its original conversation. Interactive Rooms actions require a message turn.".into(),
		));
	}
	let line = match verb {
		Verb::Join => verbs::join(request, &turn).await?,
		Verb::Say => verbs::say(request, &turn).await?,
		Verb::Send => verbs::send(request, &turn).await?,
		Verb::Command => verbs::command(request, &turn).await?,
		Verb::Workspace => verbs::workspace(&turn).await?,
		Verb::Members => verbs::members(&turn).await?,
		Verb::Actions => verbs::actions(&turn)?,
		Verb::TaskCheckpoint => {
			let root = store::directory(&turn.bot)?;
			super::checkpoints::run(&root, turn.id, request, |handle| turn.checkpoint_grant(&root, handle))?
		}
		Verb::Remind | Verb::Schedule | Verb::Reminders | Verb::CancelReminder => {
			reminders::run(request, verb, &turn).await?
		}
		Verb::Background | Verb::Backgrounds | Verb::StopBackground => background::run(request, verb, &turn).await?,
	};
	Ok(line)
}

/// The value of a flag the verb cannot go without.
fn required<'a>(request: &'a Request, flag: &str) -> Result<&'a str, Error> {
	request
		.single(flag)?
		.filter(|v| !v.is_empty())
		.ok_or_else(|| Error::Usage(format!("--{flag} is required")))
}

/// The scope `conversation` holds for this access now: the grant and the
/// route a post there takes.
async fn held(live: &Live, conversation: &str, budget: Budget) -> Result<Scope, Error> {
	let snapshot = budget
		.within(Step::Call, live.view.posting_snapshot())
		.await
		.ok_or_else(failure::nothing_sent)?
		.map_err(|cause| failure::call(&cause))?;
	Scope::held(&live.grant, conversation, &snapshot)
		.ok_or_else(|| Error::Usage("this conversation holds no active posting route".into()))
}

/// Attach for one action. The bot directory's link is the only authority.
async fn attach(dir: &std::path::Path) -> Result<Live, Error> {
	let link = Link::load(&store::directory(dir)?)?.ok_or_else(|| {
		Error::Config(format!(
			"this bot directory {} Start serve with --link first",
			words::NO_SESSION_LINK
		))
	})?;
	Dial::new(link, None)?
		.attach()
		.await
		.map_err(|cause| failure::attach(&cause))
}

/// Run `action` on a fresh attachment and close it afterwards, all within the
/// verb's budget. A verb whose attach ran out of it sent nothing.
async fn with_view<F, Fut>(turn: &Turn, action: F) -> Result<Value, Error>
where
	F: FnOnce(std::rc::Rc<Live>) -> Fut,
	Fut: std::future::Future<Output = Result<Value, Error>>,
{
	with_bot_view(&turn.bot, turn.budget, turn.private_scope.clone(), action).await
}

async fn with_bot_view<F, Fut>(
	dir: &std::path::Path,
	budget: Budget,
	scope: Option<super::rooms::Scope>,
	action: F,
) -> Result<Value, Error>
where
	F: FnOnce(std::rc::Rc<Live>) -> Fut,
	Fut: Future<Output = Result<Value, Error>>,
{
	let attached = budget
		.within(Step::Attach, attach(dir))
		.await
		.ok_or_else(failure::nothing_sent)??;
	if let Some(scope) = scope {
		let grant = attached.grant.clone();
		attached
			.view
			.require_snapshot(move |snapshot| scope.matches(&grant, snapshot));
		budget
			.within(Step::Call, attached.view.posting_snapshot())
			.await
			.ok_or_else(failure::nothing_sent)?
			.map_err(|cause| failure::call(&cause))?;
	}
	let live = std::rc::Rc::new(attached);
	let result = action(live.clone()).await;
	// best-effort: the verb's own result is the report, and the process
	// exits next, which drops the Host whether or not it closed cleanly or
	// within the budget.
	let _ = budget.until_spent(live.close()).await;
	result
}
