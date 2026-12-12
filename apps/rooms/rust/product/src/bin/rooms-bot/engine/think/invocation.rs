//! Prepare and run one fresh or resumed harness invocation for a turn, or
//! the turn on the conversation's waiting thread.
use super::feed::Feed;
use super::*;
use crate::bot::{harness::Stdin, harness_sessions::SHARED_STEM, ledger::AgentLine, rooms::Handle, runner::thread};
use rooms_application::room::line_ref::LineRef;

/// Everything one invocation needs, so a failed resume can run again fresh.
struct Inputs<'a> {
	shared: bool,
	route_stem: &'a str,
	scheduled: Option<&'a dyn crate::bot::harness::ScheduledHarness>,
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
	inbox: Option<&'a std::path::Path>,
	/// When the reply's deadline passes.
	ends: Instant,
}

async fn invoke<R: Rooms>(
	env: &Env<'_, R>,
	inputs: &Inputs<'_>,
	session: Option<&str>,
	stop: &mut watch::Receiver<bool>,
) -> Result<Ran, Error> {
	let left = inputs.ends.saturating_duration_since(Instant::now());
	let turn_file = env.store.turn_file(inputs.place.record)?;
	let project = inputs.shared || env.config.workdir.is_some();
	let mut current = act::turn_file::Current::new(
		inputs.id,
		inputs.sends,
		left,
		project.then(|| inputs.place.workdir.to_path_buf()),
	);
	if inputs.shared {
		current.route = Some(act::turn_file::Route::new(inputs.conversation.as_str())?);
	}
	current.write(&turn_file)?;
	let ran = invoke_with(env, inputs, session, (&turn_file, left), current.route.as_ref(), stop).await;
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
	(turn_file, left): (&std::path::Path, Duration),
	route: Option<&act::turn_file::Route>,
	stop: &mut watch::Receiver<bool>,
) -> Result<Ran, Error> {
	let prompt_for = |resume| {
		let prompt = (inputs.prompt)(resume)?;
		Ok(match route {
			None => prompt,
			Some(route) => route.prompt(inputs.origin.kind, &prompt),
		})
	};
	let feed = env.feed(inputs.id);
	let mut sink = |step| {
		if let Some(feed) = &feed {
			feed.step(step);
		}
	};
	// A scheduled check-in is nobody's asking, so nothing is said to it.
	let told = || {
		let (open, said) = match inputs.scheduled {
			Some(_) => (None, tokio::sync::mpsc::channel(1).1),
			None => {
				let (open, said) = env.steers.open(inputs.conversation, inputs.id, feed.clone());
				(Some(open), said)
			}
		};
		let told = Told::new(said, feed.as_ref().map(|feed| feed.called_off()));
		let told = match &feed {
			Some(feed) => {
				let (answering, replied) = feed.answers();
				let told = told.answered(replied, answering, thread::REQUEST_WAIT).continuing(
					feed.direct_run(|turn, scope| env.ledger.borrow_mut().bind_reply_route(env.store, turn, scope)),
				);
				match feed.room_asker() {
					Some(author) if answering.questions => {
						let conversation = inputs.conversation;
						told.observing(move || env.rooms.asker_presence(conversation, author))
					}
					_ => told,
				}
			}
			None => told,
		};
		(open, told)
	};
	let stem = inputs.place.record;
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
			() = thread::vacated(&env.threads, stem) => {}
		}
		if inputs.scheduled.is_none() || !env.threads.borrow_mut().let_go_parked(stem) {
			break;
		}
	}
	let _opening = thread::Threads::opening(&env.threads, stem);
	let parked = match inputs.scheduled {
		Some(_) => None,
		None => env.threads.borrow_mut().take(stem),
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
	let mut left = left;
	if let Some(thread::Parked { live, mut shown, .. }) = parked {
		let watch = inputs.shared.then(|| live.watch());
		let prompt = match prompt_for(true) {
			Ok(prompt) => prompt,
			Err(error) => {
				park(env, inputs, Some(live), shown);
				return Err(error);
			}
		};
		let (_open, told) = told();
		log_start(env, inputs, left);
		match thread::take(live, prompt, env.harness, stop, inputs.shared).await {
			Ok(taken) => {
				if let Some(watch) = watch {
					shown =
						super::super::shown_threads::show(env, watch, inputs.origin.clone(), inputs.route_stem).await;
				}
				// The agent works on the prompt while the turn is shown, and is
				// heard once it is, as a new thread is.
				if let Some(handle) = shown {
					super::super::shown_threads::name_word(env, handle, inputs.conversation).await;
					super::super::shown_threads::publish_direct(env, handle).await;
				}
				if let (Some(feed), Some(shown)) = (&feed, shown) {
					link_thread(env, inputs, feed, shown).await;
				}
				// Showing and linking the turn took time.
				left = inputs.ends.saturating_duration_since(Instant::now());
				let hearing = thread::Hearing {
					harness: env.harness,
					told,
					deadline: left,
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
		// Its process took time to close.
		left = inputs.ends.saturating_duration_since(Instant::now());
	}
	let prompt = prompt_for(session.is_some())?;
	let turn = Turn {
		prompt: &prompt,
		system: inputs.system,
		session,
		workdir: inputs.place.workdir,
		home: inputs.home,
		inbox: inputs.inbox,
		state: inputs.state,
		model: env.config.model.as_deref(),
		permission: env.config.permission,
		extensions: env.config.extensions,
	};
	let mut invocation = match inputs.scheduled {
		Some(adapter) => adapter.scheduled_invocation(&turn),
		None => env.harness.invocation(&turn),
	};
	if inputs.shared
		&& let Stdin::Thread { thread, .. } = &mut invocation.stdin
	{
		thread.separate_audience();
	}
	invocation.env.extend([
		(act::TURN_BOT.into(), env.store.root().into()),
		(act::TURN_FILE.into(), turn_file.into()),
		(home::TURN_HOME.into(), inputs.home.into()),
	]);
	if !inputs.shared {
		invocation
			.env
			.push((act::TURN_CONVERSATION.into(), inputs.conversation.as_str().into()));
	}
	log_start(env, inputs, left);
	let (_open, told) = told();
	if matches!(invocation.stdin, Stdin::Thread { .. }) {
		let opened = match thread::open(invocation, crate::bot::fault::thread_idle(), &inputs.place, &mut *stop)? {
			Ok(opened) => opened,
			Err(ran) => return Ok(ran),
		};
		let shown =
			super::super::shown_threads::show(env, opened.watch(), inputs.origin.clone(), inputs.route_stem).await;
		if let (Some(feed), Some(shown)) = (&feed, shown) {
			link_thread(env, inputs, feed, shown).await;
		}
		// Showing and linking the thread took time.
		left = inputs.ends.saturating_duration_since(Instant::now());
		let hearing = thread::Hearing {
			harness: env.harness,
			told,
			deadline: left,
			shutdown: &mut *stop,
			sink: &mut sink,
		};
		let (ran, kept) = opened.first(hearing).await;
		park(env, inputs, kept, shown);
		return Ok(ran);
	}
	runner::run(env.harness, invocation, told, &inputs.place, left, stop, &mut sink).await
}

/// Link the turn and the thread it runs on, shown as `shown`, both ways: the
/// transcript's head names the thread, and the thread lists the turn.
async fn link_thread<R: Rooms>(env: &Env<'_, R>, inputs: &Inputs<'_>, feed: &Feed, shown: Handle) {
	let asked = env.ledger.borrow().asked(inputs.id);
	let line = agent_line(env, inputs).await;
	feed.thread(env.rooms, shown).await;
	let posted = line.is_some();
	super::super::shown_threads::turn(env, shown, feed, (asked, line)).await;
	if posted && inputs.origin.kind == crate::bot::rooms::Kind::Room {
		super::super::shown_threads::publish(env, shown, inputs.conversation).await;
	}
}

/// The agent's own line that links the turn, named by this member's
/// nickname in its conversation, the number the session kept it under (the
/// room's line id, or the author's number in a direct conversation), and the
/// bot's clock. The line posts before the agent starts, within the opening's
/// bound. A turn whose line has not posted by then, or posted with no number,
/// names none, because a recorded turn never changes.
async fn agent_line<R: Rooms>(env: &Env<'_, R>, inputs: &Inputs<'_>) -> Option<LineRef> {
	let AgentLine::Posted { line, .. } = env.ledger.borrow().agent_line(inputs.id)?.clone() else {
		return None;
	};
	let nick = match env.rooms.own_nick(inputs.conversation).await {
		Ok(Some(nick)) => nick,
		Ok(None) => return None,
		Err(error) => {
			// tolerant: the turn lists with no agent line, as one that has not posted.
			env.store.log(&format!(
				"turn {}: the agent line's sender is unknown: {}",
				inputs.id.0, error.message
			));
			return None;
		}
	};
	let at = u64::try_from(crate::bot::stamp::since_epoch().as_millis()).ok()?;
	LineRef::new(line, nick, at).ok()
}

fn log_start<R: Rooms>(env: &Env<'_, R>, inputs: &Inputs<'_>, left: Duration) {
	env.store.log(&format!(
		"turn {}: the agent starts with {} ms of the reply's deadline left",
		inputs.id.0,
		left.as_millis()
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
			inputs.place.record.to_owned(),
			inputs.conversation.clone(),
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
	let invoked = match env.feed(id) {
		Some(feed) => feed.pump(env.rooms, invoke(env, inputs, session, stop)).await,
		None => invoke(env, inputs, session, stop).await,
	};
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

/// One run of the harness, within what is left before `ends`. Everything that
/// can fail on storage happens before the run is recorded as started, and a
/// harness that could not be started puts the record back, so only a harness
/// that ran counts against the turn. Keeping the session id afterwards is best
/// effort, since a lost id costs one resume and never a rerun.
pub(super) async fn attempt<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	asked: &Asked,
	(spent, before): (u32, Runs),
	ends: Instant,
	stop: &mut watch::Receiver<bool>,
) -> Result<Run, Error> {
	let interrupted = before.progress != Progress::Ready;
	let conversation = &asked.conversation;
	let name = env.harness.name();
	let scheduled = if env.ledger.borrow().scheduled(id).is_some() {
		let Some(adapter) = env.harness.scheduled() else {
			return Ok(Run::GiveUp(Cause::decided(
				None,
				&format!("{name} cannot run a tool-free scheduled check-in"),
				None,
			)));
		};
		Some(adapter)
	} else {
		None
	};
	let shared = scheduled.is_none() && env.config.shared_session();
	let _agent = if shared {
		tokio::select! {
			() = stopping(&mut *stop) => return Ok(Run::NotStarted),
			lease = env.shared_agent.lock() => Some(lease),
		}
	} else {
		None
	};
	let data_scope = env.ledger.borrow().scope(id).cloned();
	let stem = store::data_stem(conversation, data_scope.as_ref());
	let managed_workdir = env.store.workdir(&stem)?;
	let workdir = env.config.agent_directory(env.store.root(), &managed_workdir);
	if env.config.shared_session() && env.config.workdir.is_none() {
		std::fs::create_dir_all(&workdir).map_err(Error::io("creating the bot's agent workspace"))?;
	}
	let inbox = (workdir.as_ref() != managed_workdir).then(|| inbox::path(&managed_workdir));
	let groups = env.store.groups()?;
	let record = if shared { SHARED_STEM } else { &stem };
	let state = env.store.harness_state(name, record);
	let ring = if scheduled.is_some() {
		context::check_in(env.store, &stem)?
	} else {
		context::lines(env.store, &stem)?
	};
	let triggers = asked.triggers.clone();
	// A stop ends the fetches at their next read, so no write is cut between
	// its steps, and the run does not start. An inbox that could not be
	// cleared in the fetches' time is never the harness's: the attempt ends
	// out of time.
	let fetched = inbox::fetch(
		(env.rooms, env.store),
		&managed_workdir,
		id,
		&triggers,
		inbox::fetch_ends(ends),
		stopping(&mut *stop),
	)
	.await;
	if *stop.borrow() {
		return Ok(Run::NotStarted);
	}
	let Some(mut fetched) = fetched else {
		return Ok(super::run_of(env, &format!("turn {}", id.0), Finish::TimedOut));
	};
	if inbox.is_some() {
		for files in &mut fetched {
			inbox::use_absolute_paths(&managed_workdir, files);
		}
	}
	let listing = home::listing(env.store.root());
	if listing.unnamed > 0 {
		env.store.log(&format!(
			"turn {}: {} memory files have names that are not plain text, so the prompt leaves them out",
			id.0, listing.unnamed
		));
	}
	// Every run after the turn's first is told what the bot's own claims say
	// the earlier runs' actions did, whatever ended them. The claims are read
	// as each run starts, so a run that follows another within the attempt
	// reads what the loop settled meanwhile.
	let turn_prompt = |history: bool| {
		if let Some(scheduled) = env.ledger.borrow().scheduled(id) {
			return Ok(prompt::check_in(&ring, &scheduled.task));
		}
		// A line that opens with a command the agent offers is asked as
		// written, so the agent runs its command. It is a turn of its own.
		if let [trigger] = triggers.as_slice()
			&& trigger
				.command()
				.is_some_and(|name| env.shown_threads.offers(&stem, name))
		{
			return Ok(trigger.text.clone());
		}
		let acted = opens::action::earlier(env.store.root(), id)?;
		let earlier = interrupted || !acted.is_empty();
		let mut prompt = prompt::turn(
			&listing,
			&ring,
			&triggers,
			&fetched,
			earlier.then_some(prompt::Earlier {
				history,
				actions: &acted,
			}),
		);
		if let Some(speech) = env
			.ledger
			.borrow()
			.private_speech(id)
			.filter(|speech| !speech.text.is_empty())
		{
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
	let system = if scheduled.is_some() {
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
			scheduled_check_ins: env.harness.scheduled().is_some(),
			instructions: instructions.as_deref(),
		})
	};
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
			record,
		},
		sends: asked
			.triggers
			.first()
			.map_or_else(Default::default, |trigger| trigger.thread),
		origin: &super::super::shown_threads::Origin {
			conversation: conversation.clone(),
			kind: asked.kind,
			direct_scope: env.ledger.borrow().scope(id).cloned(),
		},
		state: &state,
		home: &home,
		inbox: inbox.as_deref(),
		ends,
	};
	let stored = if scheduled.is_none() {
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
	let (ran, fresh) = run_resuming(env, id, &inputs, stored.as_deref(), (spent, before), stop).await?;
	for note in &ran.notes {
		env.store.log(&format!("{tag}: {note}"));
	}
	if scheduled.is_none() {
		keep_session(env, (id, &stem), &tag, conversation, &ran, fresh);
	}
	Ok(run_of(env, &tag, ran.finish))
}

/// Run the harness on the stored session, and once more on a new one when
/// that crash proves the stored one unusable. Returns the last run and
/// whether a new session was tried.
///
/// A crash proves the stored session unusable only when the agent never gave
/// a sign that it reached the session. An agent that named it or began work
/// was ended by something else, and the next run resumes it again.
async fn run_resuming<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	inputs: &Inputs<'_>,
	stored: Option<&str>,
	(spent, before): (u32, Runs),
	stop: &mut watch::Receiver<bool>,
) -> Result<(Ran, bool), Error> {
	let mut ran = run_once(env, id, inputs, stored, (spent, before), stop).await?;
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

/// Remember the session a run reached, or forget one that was lost or that
/// only a fresh run got past, so it is never given to the harness again.
fn keep_session<R: Rooms>(
	env: &Env<'_, R>,
	(id, stem): (TurnId, &str),
	tag: &str,
	conversation: &ConversationId,
	ran: &Ran,
	fresh: bool,
) {
	let name = env.harness.name();
	let lost = matches!(ran.finish, Finish::LostSession(_));
	let kept = match &ran.session {
		Some(session) if !lost && env.config.shared_session() => {
			env.harness_sessions
				.borrow_mut()
				.keep_shared(env.store, name, Some(session))
		}
		Some(session) if !lost => env.harness_sessions.borrow_mut().remember_scoped(
			env.store,
			name,
			conversation,
			session,
			env.ledger.borrow().scope(id),
		),
		_ if lost || fresh => {
			env.shown_threads.forget(stem);
			if env.config.shared_session() {
				env.harness_sessions.borrow_mut().keep_shared(env.store, name, None)
			} else {
				env.harness_sessions.borrow_mut().forget(env.store, name, conversation)
			}
		}
		_ => Ok(()),
	};
	if let Err(error) = kept {
		// tolerant: the turn's answer stands. The next message starts a new
		// harness session, or resumes a stale one the runner then refuses.
		env.store
			.log(&format!("{tag}: keeping the harness session failed: {error}"));
	}
}

#[cfg(test)]
#[cfg(feature = "test-support")]
mod tests;
