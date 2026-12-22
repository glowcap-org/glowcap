//! A serving loop over the stand-in session and the scripted agent's
//! harness, for tests that drive [`Loop`] itself.
use super::*;
use crate::bot::{
	config::{Config, DEFAULT_CONVERSATION_LIMIT, DEFAULT_DEADLINE_SECS},
	conversations::Conversations,
	harness::{self, Own, Permission},
	harness_sessions::HarnessSessions,
	rooms::files::Files,
	status::Facts,
};
use rooms_testing::scratch::Scratch;

/// What a test [`Env`] borrows.
pub(super) struct Parts {
	pub store: Store,
	pub rooms: Files,
	pub config: Config,
	harness: Own,
	pub scratch: Scratch,
}

pub(super) fn parts(label: &str) -> Parts {
	let scratch = Scratch::create(label);
	let store = Store::open(&scratch.join("bot")).unwrap();
	std::fs::create_dir_all(scratch.join("session")).unwrap();
	let rooms = Files::open(&scratch.join("session"));
	let config = Config {
		harness: "scripted".into(),
		model: None,
		effort: None,
		permission: Permission::Safe,
		extensions: harness::Extensions::None,
		watch_detail: rooms_application::live::Detail::Outline,
		glowcap: "glowcap".into(),
		deadline_secs: DEFAULT_DEADLINE_SECS,
		conversation_limit: DEFAULT_CONVERSATION_LIMIT,
		instructions: None,
		workdir: None,
		session_scope: Default::default(),
	};
	let harness = harness::lookup("scripted", std::path::Path::new("glowcap")).unwrap();
	Parts {
		store,
		rooms,
		config,
		harness,
		scratch,
	}
}

impl Parts {
	/// An environment with an empty ledger.
	pub(super) fn env(&self) -> Env<'_, Files> {
		let ledger = Ledger::start(&self.store, Cursor::start()).unwrap();
		let core = Core::new(
			&self.rooms,
			&self.store,
			ledger,
			Facts::default(),
			BTreeSet::new(),
			Publishing::Status,
		);
		Env::new(
			core,
			&self.config,
			&self.harness,
			HarnessSessions::default(),
			Conversations::default(),
		)
	}
}
