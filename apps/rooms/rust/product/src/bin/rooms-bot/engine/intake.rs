//! What the loop does with one batch of events: number each event, skip the
//! ones a turn already took, note who was heard from, keep context, and queue
//! triggers with the cursor a restart would read from to see them again.
//! [`admit`] then makes them turns in the ledger, so a restart neither loses
//! nor repeats them.
use super::{
	Env, Loop, Read,
	acts::Heard,
	lanes::{Lanes, Queued},
	steer::{Steers, Told},
};
use crate::bot::{
	classify::{self, Class, ContextLine, Seq, Trigger},
	context,
	error::Error,
	gate::{Decision, Gate},
	inbox::{self, Fetched},
	ledger::{Asked, Ledger, TurnId},
	rooms::{Batch, ConversationId, Rooms},
	store::{self, Store},
};
use std::{
	collections::{BTreeMap, BTreeSet},
	time::Duration,
};
use tokio::time::Instant;

/// How long a line's files may take to save before the working turn is told
/// the line, a share of which the fetch spends (`inbox::fetch_ends`).
const STEER_FETCH: Duration = Duration::from_secs(40);

/// The files of the lines that steer a working turn, saved and waiting to
/// be told with their line, by the line's number.
pub(super) type Saved = BTreeMap<Seq, Vec<Fetched>>;

/// The fetch of one steering line's files, with the line's number.
pub(super) type Fetching<'a> = std::pin::Pin<Box<dyn Future<Output = (Seq, Vec<Fetched>)> + 'a>>;

/// A line that would steer the working turn `turn` once its files are saved.
pub struct Wanted {
	conversation: ConversationId,
	turn: TurnId,
	trigger: Trigger,
}

pub fn take<R: Rooms>(state: &mut Loop<'_, R>, batch: Batch) {
	let env = state.env;
	report_losses(env, &batch);
	let mut before = state.read.cursor.clone();
	let mut seq = state.read.seq;
	let mut context: BTreeMap<String, Vec<ContextLine>> = BTreeMap::new();
	let mut heard = BTreeSet::new();
	for event in &batch.events {
		let this = seq;
		seq = seq.next();
		if let crate::bot::rooms::Body::Line(line) = &event.body
			&& line.change == crate::bot::rooms::Change::Said
			&& let crate::bot::rooms::Sender::OwnDirect { operation, scope } = &line.sender
			&& let Err(error) =
				crate::bot::direct_context::confirmed(env.store.root(), scope, operation, &line.text, this)
		{
			env.store.log(&format!("remembering a settled private post: {error}"));
		}
		let covered = env.ledger.borrow().covers(&event.cursor);
		if !covered {
			let own = env.thread_words().get(&event.conversation);
			match classify::classify(event, this, own) {
				Class::Ignore => {}
				Class::Malformed(reason) => env
					.store
					.log(&format!("skipped an event in {}: {reason}", event.conversation)),
				Class::Context(line) => {
					heard.insert(event.conversation.clone());
					let scope = match &event.body {
						crate::bot::rooms::Body::Line(line) => match &line.sender {
							crate::bot::rooms::Sender::DirectPeer(scope)
							| crate::bot::rooms::Sender::OpeningPeer(scope, _) => Some(scope),
							_ => None,
						},
						crate::bot::rooms::Body::Other => None,
					};
					let stem = crate::bot::store::data_stem(&event.conversation, scope);
					context.entry(stem).or_default().push(line);
				}
				Class::Act(line) => {
					let heard = Heard {
						conversation: event.conversation.clone(),
						line,
					};
					if !env.acts.hear(heard) {
						env.store.log("an act was dropped: too many wait to be taken");
					}
				}
				Class::Trigger(trigger) => {
					heard.insert(event.conversation.clone());
					state.lanes.queue(
						&event.conversation,
						Queued {
							trigger,
							kind: event.kind,
							before: before.clone(),
						},
					);
				}
			}
		}
		before = event.cursor.clone();
	}
	state.read = Read {
		cursor: batch.cursor,
		seq,
	};
	keep_context(state, &heard, context);
	state.publish();
}

/// Count and log what the session could not give in full.
fn report_losses<R: Rooms>(env: &Env<'_, R>, batch: &Batch) {
	if batch.gap {
		env.facts.borrow_mut().gaps += 1;
		env.store
			.log("the session no longer held some events and resumed past them");
	}
	if batch.unavailable {
		env.facts.borrow_mut().unavailable += 1;
		env.store.log("the session could not present some events");
	}
	if batch.unreadable > 0 {
		env.facts.borrow_mut().unreadable += batch.unreadable as u64;
		env.store.log(&format!(
			"skipped {} event(s) whose rows could not be read",
			batch.unreadable
		));
	}
}

/// Record the conversations heard and append the context lines, within the
/// bound on the conversations the bot keeps.
fn keep_context<R: Rooms>(
	state: &Loop<'_, R>,
	heard: &BTreeSet<ConversationId>,
	mut context: BTreeMap<String, Vec<ContextLine>>,
) {
	let env = state.env;
	let noted = state.hear(&env.ledger.borrow(), heard);
	if let Err(error) = noted {
		// tolerant: until the bound holds again, these lines are not kept as
		// context, so no conversation's state grows past it. The next batch
		// tries to let the oldest conversation go again.
		env.store
			.log(&format!("letting go of conversations past the bound: {error}"));
		context.clear();
	}
	for (conversation, lines) in context {
		if let Err(error) = context::append(env.store, &conversation, lines) {
			// tolerant: context is advice for the harness, so a ring that
			// cannot be written loses these lines and the turn goes on.
			env.store.log(&format!("keeping context for {conversation}: {error}"));
		}
	}
}

/// Apply each decision in event order. A paid request is said to the
/// conversation's working turn when its asker sent it and nothing waits
/// behind that turn, and otherwise joins the newest unstarted turn with room.
/// A refusal either opens a separate delivery or moves past an event already
/// covered by this window's notice.
pub fn admit<R: Rooms>(state: &mut Loop<'_, R>) -> Result<(), Error> {
	// A line waits for its files, and what was read after it waits behind it.
	if state.fetching.is_some() {
		return Ok(());
	}
	let wanted = hold(
		&mut state.lanes,
		&mut state.env.ledger.borrow_mut(),
		state.env.store,
		&mut state.gate,
		&state.env.steers,
		(&mut state.unsent, &mut state.saved),
	)?;
	if let Some(wanted) = wanted {
		let env = state.env;
		state.fetching = Some(Box::pin(async move {
			let fetched = save(env, &wanted).await;
			(wanted.trigger.seq, fetched)
		}));
	}
	Ok(())
}

impl<R: Rooms> Loop<'_, R> {
	/// A steering line's files are saved, and the line is told with them.
	pub(super) fn fetched(&mut self, (seq, fetched): (Seq, Vec<Fetched>)) {
		self.fetching = None;
		self.saved.insert(seq, fetched);
	}
}

/// Save the files of the line `wanted` names in the working directory of the
/// turn it would steer, and say what became of each. They go beside what the
/// turn's inbox holds, and a failure to save one is told with the line.
async fn save<R: Rooms>(env: &Env<'_, R>, wanted: &Wanted) -> Vec<Fetched> {
	let stem = store::data_stem(&wanted.conversation, env.ledger.borrow().scope(wanted.turn));
	let ends = inbox::fetch_ends(Instant::now() + STEER_FETCH);
	let fetched = match env.store.workdir(&stem) {
		Ok(workdir) => {
			let triggers = std::slice::from_ref(&wanted.trigger);
			inbox::fetch_more((env.rooms, env.store), &workdir, wanted.turn, triggers, ends).await
		}
		Err(error) => {
			let reason = format!("the working directory could not be made: {error}");
			return wanted
				.trigger
				.files
				.iter()
				.map(|_| Fetched::Skipped(reason.clone()))
				.collect();
		}
	};
	fetched.into_iter().next().unwrap_or_default()
}

fn hold(
	lanes: &mut Lanes,
	ledger: &mut Ledger,
	store: &Store,
	gate: &mut Gate,
	steers: &Steers,
	(sends, saved): (&mut Vec<(TurnId, ConversationId, super::Stage)>, &mut Saved),
) -> Result<Option<Wanted>, Error> {
	while let Some(unheld) = lanes.oldest_unheld() {
		let trigger = unheld.trigger;
		let seq = trigger.seq;
		// A line's saved files stay saved until it leaves its lane, so an
		// error before then leaves them for the retry to tell.
		let files = saved.get(&trigger.seq).map(Vec::as_slice);
		ledger.durable(store)?;
		let conversation = unheld.conversation;
		match gate.decide(store, &conversation, &trigger, ledger.cursor_seq())? {
			Decision::Start => {
				// A line that waits behind the working turn keeps its place, so
				// what its sender says after it is never heard before it.
				if unheld.newest.is_none() {
					match steers.tell(ledger, store, &conversation, (&trigger, files))? {
						Told::Yes => {
							saved.remove(&trigger.seq);
							lanes.resolved(&conversation);
							continue;
						}
						Told::Fetch(turn) => {
							return Ok(Some(Wanted {
								conversation,
								turn,
								trigger,
							}));
						}
						Told::Not => {}
					}
				}
				let id = match unheld.newest {
					Some(id) if ledger.can_extend(id, &trigger) => {
						ledger.extend(store, id, vec![trigger])?;
						id
					}
					_ if ledger.has_room() => ledger.begin(
						store,
						Asked {
							conversation: conversation.clone(),
							kind: unheld.kind,
							triggers: vec![trigger],
						},
					)?,
					_ => break,
				};
				lanes.held(&conversation, 1, id);
			}
			Decision::Notify(until) => {
				if !ledger.has_room() {
					break;
				}
				let id = ledger.notice(store, conversation.clone(), &trigger, until)?;
				store.log(&format!(
					"hourly limit in {conversation}: skipped an addressed request; retry at {}",
					crate::bot::stamp::rfc3339(until)
				));
				lanes.resolved(&conversation);
				sends.push((id, conversation, super::Stage::Notice));
			}
			Decision::Skip => {
				ledger.advance(store, &trigger.event, trigger.seq.next())?;
				lanes.resolved(&conversation);
			}
		}
		saved.remove(&seq);
	}
	Ok(None)
}

#[cfg(test)]
mod tests;
