//! Prepare and run one fresh or resumed harness invocation for a turn, or
//! the turn on the conversation's waiting thread.
mod session;

use super::super::shown_threads::{self, turn_link};
use super::*;
use crate::bot::runner::thread;

/// Everything one invocation needs, so a failed resume can run again fresh.
struct Inputs<'a> {
	shared: bool,
	route_stem: &'a str,
	/// Whether the turn is a scheduled check-in, which runs tool-free in a
	/// fresh session that is never kept.
	scheduled: bool,
	id: TurnId,
	conversation: &'a ConversationId,
	/// The turn's prompt for a run that does or does not resume a session.
	prompt: &'a dyn Fn(bool) -> Result<String, Error>,
	system: &'a str,
	place: Place<'a>,
	/// Where the lines the turn sends belong.
	sends: crate::bot::rooms::Spot,
	/// Where the turn runs, which a thread it opens is shown as running in.
	origin: &'a super::super::shown_threads::Origin,
	state: &'a std::path::Path,
	home: &'a std::path::Path,
	inbox: Option<&'a inbox::Reach>,
	/// What became of the files of the lines the turn holds.
	files: &'a inbox::Outcomes,
	/// The reply's deadline, which the agent's work moves.
	deadline: &'a Deadline,
}

async fn invoke<R: Rooms>(
	env: &Env<'_, R>,
	inputs: &Inputs<'_>,
	session: Option<&str>,
	stop: &mut watch::Receiver<bool>,
) -> Result<Ran, Error> {
	let turn_file = env.store.turn_file(inputs.place.whose.record())?;
	let project = inputs.shared || env.config.workdir.is_some();
	let mut current = act::turn_file::Current::new(
		inputs.id,
		inputs.sends,
		inputs.deadline.record(),
		project.then(|| inputs.place.workdir.to_path_buf()),
	)?;
	if !inputs.scheduled {
		current.tools = act::Verb::tools(inputs.origin.kind, env.config.permission, env.harness);
	}
	if inputs.shared {
		current.route = Some(act::turn_file::Route::new(inputs.conversation.as_str())?);
	}
	current.write(&turn_file)?;
	let ran = invoke_with(env, inputs, session, (&turn_file, &mut current), stop).await;
	if let Err(error) = act::turn_file::clear(&turn_file) {
		// tolerant: a verb run before the next turn then acts for this one, and
		// the ledger refuses it as a turn no longer running.
		env.store
			.log(&format!("turn {}: removing the turn file failed: {error}", inputs.id.0));
	}
	ran
}

/// Run the turn on the conversation's waiting thread, or on a new harness
/// process.
async fn invoke_with<R: Rooms>(
	env: &Env<'_, R>,
	inputs: &Inputs<'_>,
	session: Option<&str>,
	(turn_file, current): (&std::path::Path, &mut act::turn_file::Current),
	stop: &mut watch::Receiver<bool>,
) -> Result<Ran, Error> {
	let route = current.route.clone();
	let route = route.as_ref();
	let prompt_for = |resume| {
		let prompt = (inputs.prompt)(resume)?;
		Ok(match route {
			None => prompt,
			Some(route) => route.prompt(inputs.origin.kind, &prompt),
		})
	};
	let feed = env.feed(inputs.id);
	let accepts_answer_to = |key: &str| feed.as_ref().is_some_and(|feed| feed.accepts_answer_to(key));
	// A verb reads the deadline from the turn file, so the file follows the
	// deadline as the agent's work moves it.
	let mut sink = |step| {
		if let Some(feed) = &feed {
			feed.step(step);
		}
		let Some(left) = inputs.deadline.record_if_moved() else {
			return;
		};
		current.ending(left);
		if let Err(error) = current.write(turn_file) {
			// tolerant: verbs then stop at the deadline the file last held,
			// and the next step's write tries again.
			env.store
				.log(&format!("turn {}: renewing the turn file failed: {error}", inputs.id.0));
		}
	};
	let save_shared = inputs.shared && session.is_none();
	// A scheduled check-in is nobody's asking, so nothing is said to it.
	let told = || {
		let (open, said) = if inputs.scheduled {
			(None, tokio::sync::mpsc::channel(1).1)
		} else {
			let (open, said) = env
				.steers
				.open(inputs.conversation, inputs.id, feed.clone(), inputs.files.clone());
			(Some(open), said)
		};
		let mut told = Told::new(said, feed.as_ref().map(|feed| feed.called_off()));
		if save_shared {
			told = told.observing_session(|opened| session::keep_opened_shared(env, opened));
		}
		let told = match &feed {
			Some(feed) => session::ready_answers(env, inputs, feed, told).checking_requests(&accepts_answer_to),
			None => told,
		};
		(open, told)
	};
	let stem = inputs.place.whose.record();
	// A closing or starting process holds the conversation's record, and a
	// second one would collide with it. A check-in runs tool-free and fresh,
	// never on the conversation's session, so a thread waiting there closes
	// first, and the next turn resumes the stored session.
	loop {
		tokio::select! {
			() = super::super::stopping(&mut *stop) => {
				return Ok(Ran {
					finish: Finish::Cancelled,
					heard: Heard::NeverRan,
					session: None,
					notes: Vec::new(),
				});
			}
			() = thread::vacated(&env.threads, stem, inputs.origin.worker_scope(inputs.shared)) => {}
		}
		if !inputs.scheduled || !env.threads.borrow_mut().let_go_parked(stem) {
			break;
		}
	}
	let _opening = thread::Threads::opening(&env.threads, stem);
	let parked = if inputs.scheduled {
		None
	} else {
		env.threads.borrow_mut().take(stem)
	};
	let parked = match parked {
		// The session holds the instructions it opened with, so new ones need
		// a session opened again.
		Some(parked) if parked.system != inputs.system => {
			parked.live.close().await;
			env.store.log(&format!(
				"turn {}: the instructions changed, so the conversation's agent starts again",
				inputs.id.0
			));
			None
		}
		parked => parked,
	};
	if let Some(thread::Parked { live, mut shown, .. }) = parked {
		let watch = live.watch();
		let prompt = match prompt_for(true) {
			Ok(prompt) => prompt,
			Err(error) => {
				park(env, inputs, Some(live), shown);
				return Err(error);
			}
		};
		if inputs.shared
			&& let Some(ran) = session::stopped_before_prompt(env, inputs.id, inputs.deadline.ends(), stop)
		{
			park(env, inputs, Some(live), shown);
			return Ok(ran);
		}
		let (_open, told) = told();
		log_start(env, inputs);
		match thread::take(live, prompt, stop, inputs.shared).await {
			Ok(taken) => {
				if inputs.shared {
					turn_link::shared_view(
						env,
						watch,
						inputs.origin,
						inputs.route_stem,
						feed.as_ref().map(|feed| (inputs.id, feed)),
					);
				} else if shown.is_some() {
					shown = shown_threads::show(env, Some(watch), inputs.origin.clone(), inputs.route_stem, 0).await;
					if let (Some(feed), Some(handle)) = (&feed, shown) {
						turn_link::running(env, (inputs.id, inputs.conversation, inputs.origin.kind), feed, handle)
							.await;
					}
				}
				let hearing = thread::Hearing {
					told,
					deadline: inputs.deadline.clone(),
					shutdown: &mut *stop,
					sink: &mut sink,
				};
				let (ran, kept) = taken.hear(hearing).await;
				park(env, inputs, kept, shown);
				return Ok(ran);
			}
			Err(thread::Untaken::Stopped(stopped)) => {
				let (ran, live) = *stopped;
				park(env, inputs, Some(live), shown);
				return Ok(ran);
			}
			Err(thread::Untaken::Ended(notes)) => {
				for note in notes {
					env.store.log(&format!("turn {}: {note}", inputs.id.0));
				}
			}
		}
		env.store.log(&format!(
			"turn {}: the conversation's waiting agent could not take the turn, so a new one starts",
			inputs.id.0
		));
	}
	let prompt = prompt_for(session.is_some())?;
	let turn = Turn {
		prompt: &prompt,
		system: inputs.system,
		session: session.map(|id| crate::bot::harness::Resume {
			id: id.to_owned(),
			chosen: env.chosen_in(id),
		}),
		workdir: inputs.place.workdir,
		home: inputs.home,
		inbox: inputs.inbox,
		state: inputs.state,
		model: env.config.model.as_deref(),
		effort: env.config.effort.as_deref(),
		permission: env.config.permission,
		extensions: env.config.extensions,
		check_in: inputs.scheduled,
	};
	let mut invocation = env.harness.invocation(&turn);
	if inputs.shared && invocation.resume.as_deref() != session {
		return Ok(Ran {
			finish: Finish::LostSession("the adapter cannot resume the saved session ID".into()),
			heard: Heard::NeverRan,
			session: None,
			notes: Vec::new(),
		});
	}
	if inputs.shared {
		invocation.thread.separate_audience();
	}
	invocation.carry_turn(act::turn_environment(
		env.store.root(),
		turn_file,
		inputs.home,
		(!inputs.shared).then(|| inputs.conversation.as_str()),
	));
	if inputs.shared
		&& let Some(ran) = session::stopped_before_prompt(env, inputs.id, inputs.deadline.ends(), stop)
	{
		return Ok(ran);
	}
	log_start(env, inputs);
	let (_open, told) = told();
	let opened = match thread::open_for_turn(
		invocation,
		crate::bot::fault::thread_idle(),
		&inputs.place,
		&mut *stop,
		inputs.shared,
	)? {
		Ok(opened) => opened,
		Err(ran) => return Ok(ran),
	};
	let shown = if inputs.scheduled {
		None
	} else if inputs.shared {
		turn_link::shared_view(
			env,
			opened.watch(),
			inputs.origin,
			inputs.route_stem,
			feed.as_ref().map(|feed| (inputs.id, feed)),
		);
		None
	} else {
		let shown = shown_threads::show(env, Some(opened.watch()), inputs.origin.clone(), inputs.route_stem, 0).await;
		if let (Some(feed), Some(shown)) = (&feed, shown) {
			turn_link::running(env, (inputs.id, inputs.conversation, inputs.origin.kind), feed, shown).await;
		}
		shown
	};
	let hearing = thread::Hearing {
		told,
		deadline: inputs.deadline.clone(),
		shutdown: &mut *stop,
		sink: &mut sink,
	};
	let (ran, kept) = opened.first(hearing).await;
	match kept {
		// A check-in's session is never kept, so its agent closes with the turn.
		Some(live) if inputs.scheduled => live.close().await,
		kept => park(env, inputs, kept, shown),
	}
	Ok(ran)
}

fn log_start<R: Rooms>(env: &Env<'_, R>, inputs: &Inputs<'_>) {
	env.store.log(&format!(
		"turn {}: the agent starts with {} ms of the reply's deadline left",
		inputs.id.0,
		inputs.deadline.left().as_millis()
	));
}

/// Keep a thread that can take its conversation's next turn.
fn park<R: Rooms>(
	env: &Env<'_, R>,
	inputs: &Inputs<'_>,
	kept: Option<thread::Live>,
	shown: Option<crate::bot::rooms::Handle>,
) {
	if let Some(live) = kept {
		env.threads.borrow_mut().put(
			inputs.place.whose.record().to_owned(),
			inputs.conversation.clone(),
			inputs.origin.worker_scope(inputs.shared).cloned(),
			inputs.system.to_owned(),
			live,
			shown,
		);
	}
}

/// Record run number `spent` as started on disk, then run the harness once,
/// feeding the turn's agent line meanwhile when it has one. The runner fails only when the harness
/// was not given its prompt, so the record is then put back to `before`.
async fn run_once<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	inputs: &Inputs<'_>,
	session: Option<&str>,
	(spent, before): (u32, Runs),
	stop: &mut watch::Receiver<bool>,
) -> Result<Ran, Error> {
	env.ledger.borrow_mut().start_run(env.store, id, spent)?;
	let invoked = invoke(env, inputs, session, stop).await;
	if invoked.is_err()
		&& let Err(undo) = env.ledger.borrow_mut().unstart_run(env.store, id, before)
	{
		// tolerant: the run stays recorded as started, so the next attempt
		// counts it. That costs at most one of its tries.
		env.store
			.log(&format!("turn {}: undoing a run that never started: {undo}", id.0));
	}
	invoked
}

/// One run of the harness, within what is left before `ends`. A harness
/// that could not be started puts the run record back. A first shared
/// session is saved as soon as the harness names it. Ordinary session
/// updates at settlement are best effort.
pub(super) async fn attempt<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	asked: &Asked,
	(spent, before): (u32, Runs),
	deadline: &Deadline,
	stop: &mut watch::Receiver<bool>,
) -> Result<Run, Error> {
	let ends = deadline.ends();
	let interrupted = before.progress != Progress::Ready;
	let conversation = &asked.conversation;
	let name = env.harness.name();
	let scheduled = env.ledger.borrow().scheduled(id).is_some();
	if scheduled && !env.harness.checks_in() {
		return Ok(Run::GiveUp(Cause::decided(
			None,
			&format!("{name} cannot run a tool-free scheduled check-in"),
			None,
		)));
	}
	if let Err(ended) = session::before_inbox(env, id, ends, stop) {
		return Ok(ended);
	}
	let shared = !scheduled && env.config.shared_session();
	let data_scope = env.ledger.borrow().scope(id).cloned();
	let stem = store::data_stem(conversation, data_scope.as_ref());
	let origin = shown_threads::Origin {
		conversation: conversation.clone(),
		kind: asked.kind,
		direct_scope: data_scope.filter(|scope| scope.kind() == crate::bot::rooms::Kind::Direct),
	};
	let managed_workdir = env.store.workdir(&stem)?;
	// Each turn's attachments live in its own managed directory. Fetch them
	// without holding the shared provider, so another turn can run meanwhile.
	// A file is saved for as long as it arrives, unless no reader can stop
	// the turn, and the agent's wait starts once its files are in.
	let fetch_ends = inbox::fetch_ends(ends);
	let fetch_ends = if deadline.held() {
		fetch_ends.into()
	} else {
		inbox::Ends::following(fetch_ends)
	};
	let fetched = {
		let mut called_off = env.feed(id).map(|feed| feed.called_off());
		let ending = async {
			tokio::select! {
				() = stopping(&mut *stop) => {}
				() = session::stopping_turn(&mut called_off) => {}
			}
		};
		inbox::fetch(
			(env.rooms, env.store),
			&managed_workdir,
			id,
			&asked.triggers,
			fetch_ends,
			ending,
		)
		.await
	};
	if !deadline.held() {
		deadline.heard();
	}
	if *stop.borrow() {
		return Ok(Run::NotStarted);
	}
	if env.ledger.borrow().called_off(id) {
		return Ok(Run::CalledOff);
	}
	let Some(mut fetched) = fetched else {
		if let Err(ended) = session::before_inbox(env, id, ends, stop) {
			return Ok(ended);
		}
		return Ok(Run::GiveUp(Cause::decided(
			None,
			"the bot could not prepare the attachment inbox in time. Send the message again",
			Some("Check for an attachment write that is still in progress"),
		)));
	};
	// Scheduled turns use a fresh session, but share the bot's execution slot.
	let _agent = if env.config.shared_session() {
		match session::acquire(env, id, (&origin, &stem), deadline, stop).await {
			Ok(lease) => Some(lease),
			Err(ended) => return Ok(ended),
		}
	} else {
		None
	};
	let workdir = env.config.prepare_agent_directory(env.store.root(), &managed_workdir)?;
	let inbox = inbox::reach(env.store.root(), shared, &workdir, &managed_workdir);
	let groups = env.store.groups()?;
	let whose = if shared {
		Whose::Shared
	} else {
		Whose::Conversation {
			id: conversation,
			stem: &stem,
		}
	};
	let state = env.store.harness_state(name, whose.record());
	if inbox.is_some() {
		for files in &mut fetched {
			inbox::use_absolute_paths(&managed_workdir, files);
		}
	}
	let files = inbox::Outcomes::of(&asked.triggers, fetched);
	let listing = home::listing(env.store.root());
	if listing.unnamed > 0 {
		env.store.log(&format!(
			"turn {}: {} memory files have names that are not plain text, so the prompt leaves them out",
			id.0, listing.unnamed
		));
	}
	// Every run after the turn's first is told what the bot's own claims say
	// the earlier runs' actions did, whatever ended them. The claims, the
	// conversation's recent lines and the lines the turn holds are read as each
	// run starts, so a run that follows another within the attempt reads what
	// the loop settled and kept meanwhile, and is asked what joined the turn.
	let turn_prompt = |history: bool| {
		let ledger = env.ledger.borrow();
		if let Some(scheduled) = ledger.scheduled(id) {
			return Ok(prompt::check_in(&context::check_in(env.store, &stem)?, &scheduled.task));
		}
		let triggers = ledger.held(id)?;
		if let Some(command) = prompt::command(triggers, |name| env.shown_threads.offers(&stem, &origin, name)) {
			return Ok(command.to_owned());
		}
		let acted = opens::action::earlier(env.store.root(), id)?;
		let earlier = interrupted || !acted.is_empty();
		let recent = context::recent(env.store, &stem)?;
		let mut prompt = prompt::turn(
			&listing,
			&recent,
			triggers,
			&files.listed(triggers)?,
			earlier.then_some(prompt::Earlier {
				history,
				actions: &acted,
			}),
		);
		if let Some(speech) = ledger.private_speech(id).filter(|speech| !speech.text.is_empty()) {
			prompt = format!(
				"Your earlier message in this direct conversation (JSON):\n{}\n\n{prompt}",
				serde_json::json!({"speaker":"you","text":speech.text})
			);
		}
		Ok(prompt)
	};
	let instructions = match &env.config.instructions {
		Some(path) => match config::instructions(path) {
			Ok(text) => Some(text),
			Err(error) => {
				return Ok(Run::GiveUp(Cause::decided(
					None,
					words::INSTRUCTIONS_UNREADABLE,
					Some(&format!("{error}. Fix the file --instructions names")),
				)));
			}
		},
		None => None,
	};
	let home = home::path(env.store.root());
	let system = if scheduled {
		let mut system = String::from(
			"You are answering a scheduled check-in in Rooms. Use the supplied conversation context and saved task. Only your final reply is delivered, to the original conversation.",
		);
		if let Some(instructions) = &instructions {
			system.push_str("\n\n");
			system.push_str(instructions);
		}
		system
	} else {
		prompt::system(&prompt::Facts {
			config: env.config,
			home: &home,
			conversation,
			kind: asked.kind,
			scheduled_check_ins: env.harness.checks_in(),
			instructions: instructions.as_deref(),
		})
	};
	let log = env.store.logger();
	let inputs = Inputs {
		shared,
		route_stem: &stem,
		scheduled,
		id,
		conversation,
		prompt: &turn_prompt,
		system: &system,
		place: Place {
			workdir: &workdir,
			groups: &groups,
			whose,
			log: &log,
			chosen: &env.chosen,
		},
		sends: asked
			.triggers
			.first()
			.map_or_else(Default::default, |trigger| trigger.thread),
		origin: &origin,
		state: &state,
		home: &home,
		inbox: inbox.as_ref(),
		files: &files,
		deadline,
	};
	let stored = if !scheduled {
		actions::open(env.store.root(), conversation, id)?;
		let sessions = env.harness_sessions.borrow();
		let held = env.ledger.borrow();
		let current = held.scope(id);
		if shared {
			sessions.shared(name).map(str::to_owned)
		} else if sessions.scope(name, conversation) != current {
			None
		} else {
			sessions.get(name, conversation).map(str::to_owned)
		}
	} else {
		None
	};
	let tag = format!("turn {}", id.0);
	let (mut ran, fresh) = run_resuming(env, id, &inputs, stored.as_deref(), (spent, before), stop).await?;
	for note in &ran.notes {
		env.store.log(&format!("{tag}: {note}"));
	}
	if !scheduled && !matches!(ran.finish, Finish::SessionNotSaved(_)) {
		session::keep_session(
			env,
			(id, &stem),
			&tag,
			conversation,
			&mut ran,
			(stored.as_deref(), fresh),
		);
	}
	Ok(run_of(env, &tag, ran.finish, deadline.outran()))
}

/// Resume the stored session. A shared session can only be cleared on a
/// definite provider refusal, and the request that discovered the loss ends.
/// Conversation scope can try a fresh run after a silent resume crash.
async fn run_resuming<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	inputs: &Inputs<'_>,
	stored: Option<&str>,
	(spent, before): (u32, Runs),
	stop: &mut watch::Receiver<bool>,
) -> Result<(Ran, bool), Error> {
	let mut ran = run_once(env, id, inputs, stored, (spent, before), stop).await?;
	if inputs.shared {
		return Ok((ran, false));
	}
	if let Finish::ResumeMissing(detail) = ran.finish {
		ran.finish = Finish::Failed(FailureKind::Crash, detail);
	}
	let tag = format!("turn {}", id.0);
	if let (Some(session), Finish::Failed(FailureKind::Crash, detail), Heard::Silent) = (stored, &ran.finish, ran.heard)
	{
		// The new session is another start, so it is one of the turn's tries.
		if spent.saturating_add(1) < MAX_RUNS {
			env.store.log(&format!(
				"{tag}: resuming session {session} failed ({detail}). Trying once with a new session"
			));
			let second = Runs {
				spent: spent.saturating_add(1),
				progress: Progress::Ready,
			};
			ran = run_once(env, id, inputs, None, (second.spent, second), stop).await?;
		} else {
			env.store.log(&format!(
				"{tag}: resuming session {session} failed ({detail}), and no try is left to start a new one"
			));
		}
		return Ok((ran, true));
	}
	Ok((ran, false))
}

#[cfg(test)]
#[cfg(feature = "test-support")]
mod tests;
