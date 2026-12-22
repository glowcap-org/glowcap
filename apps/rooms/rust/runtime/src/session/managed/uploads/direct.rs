//! Direct delivery sends each file's reader with its line. A source this
//! process serves is lent through a restricted shared read scope and nothing
//! is copied. A source another process serves is copied into the session's
//! hold first, because that process may leave once its send settles.
use super::super::results::{Prepared, Settlement};
use super::held::{Held, Reservation};
use super::*;
use crate::session::managed::executor::paused;
use glowcap::{
	Host,
	loam::{Continuation, EffectExecution, EffectResult, ReadInterface, ReadMethod},
};
use rooms_application::{
	content::session::effects::FILL_ROUND_MS,
	files::{self, transfer::UploadProgress},
	session::effect::Reply,
};
use rooms_glowcap::client::{Deadline, Tasks};

/// The files being copied into the hold. `files` names each one by its place
/// in the message, beside the reservation's copy at the same position.
struct Fill {
	reservation: Reservation,
	files: Vec<(usize, UploadProgress)>,
}
enum Phase {
	Admitted,
	/// This process serves every file, so nothing is copied.
	Lending,
	/// The hold has no room for the files.
	Refused(glowcap::Error),
	/// Nothing is sent yet, so a failed copy refuses the message whole.
	Copying(Fill),
	Sending {
		execution: EffectExecution,
		held: Option<Reservation>,
	},
	Finished,
}
pub(in crate::session::managed) struct Pipeline {
	host: Host,
	continuation: Continuation,
	intent: Intent,
	reply_bytes: usize,
	number: Option<rooms_application::room::message::LineId>,
	elsewhere: Elsewhere,
	phase: Phase,
}
impl Pipeline {
	pub fn new(
		host: Host,
		continuation: Continuation,
		intent: Intent,
		reply_bytes: usize,
		number: Option<rooms_application::room::message::LineId>,
		elsewhere: Elsewhere,
	) -> Self {
		Self {
			host,
			continuation,
			intent,
			reply_bytes,
			number,
			elsewhere,
			phase: Phase::Admitted,
		}
	}
	/// Reserve room for the files another process serves, once. The answer is
	/// each such file's place in the message and the capability its copy is
	/// read through, for the sender's own record of the line.
	pub fn reserve<P: Deadline + Tasks + Clone + 'static>(&mut self, held: &Held<P>) -> Vec<(usize, Ref)> {
		if !matches!(self.phase, Phase::Admitted) {
			return Vec::new();
		}
		match self.fill(held) {
			Ok(Some(copy)) => {
				let copies = copy
					.files
					.iter()
					.zip(&copy.reservation.files)
					.map(|((index, _), (root, _))| (*index, root.clone()))
					.collect();
				self.phase = Phase::Copying(copy);
				copies
			}
			Ok(None) => {
				self.phase = Phase::Lending;
				Vec::new()
			}
			Err(error) => {
				self.phase = Phase::Refused(error);
				Vec::new()
			}
		}
	}
	fn fill<P: Deadline + Tasks + Clone + 'static>(&self, held: &Held<P>) -> Result<Option<Fill>> {
		let mut remote = Vec::new();
		let mut files = Vec::new();
		for (index, description) in self.intent.files.as_slice().iter().enumerate() {
			if !self.elsewhere.serves(index) {
				continue;
			}
			let file = description.file().map_err(|error| refuse(&error.to_string()))?;
			files.push((
				index,
				UploadProgress::new(file.size()).map_err(|error| refuse(&error.to_string()))?,
			));
			remote.push(file);
		}
		if remote.is_empty() {
			return Ok(None);
		}
		Ok(Some(Fill {
			reservation: held.reserve(&self.host, &remote)?,
			files,
		}))
	}
	/// One chunk of every unfinished file, read from its source into its copy.
	async fn round(host: &Host, continuation: &Continuation, source_start: usize, copy: &mut Fill) -> Result<()> {
		for ((index, progress), (_, bytes)) in copy.files.iter_mut().zip(&copy.reservation.files) {
			if progress.complete() {
				continue;
			}
			let args = [
				Argument::Integer(progress.written() as i64),
				Argument::Integer(files::CHUNK_BYTES.min(progress.remaining()) as i64),
			];
			// Recheck original upload admission before each read.
			let source = continuation.project(source_start + *index)?;
			let value = host
				.send(&source, rooms_application::protocol_data::READ, &args)
				.await?;
			let Argument::Bytes(chunk) = value else {
				return Err(refuse("upload source returned no bytes"));
			};
			progress
				.begin(chunk.len())
				.and_then(|()| progress.acknowledge())
				.map_err(|_| refuse("upload source returned an invalid chunk"))?;
			bytes.borrow_mut().extend_from_slice(&chunk);
		}
		Ok(())
	}
	fn start(&self, held: Option<&Reservation>) -> Result<EffectExecution> {
		let intent = &self.intent;
		let mut args = Vec::with_capacity(
			1 + intent.keep.as_slice().len()
				+ intent.files.as_slice().len() * attachment::RECORD_SPAN
				+ rooms_application::open_graph::WIRE_FIELDS,
		);
		args.push(intent.caption.clone().into());
		// A posted line states the parts its poster chose after its files, and
		// the slot after its text holds `false`: this route sends no reply.
		let mut tail = Vec::new();
		if intent.upload == Kind::Post {
			let carried = rooms_application::room::carries::Carried {
				previews: rooms_application::open_graph::Selection::decode(&intent.caption, &intent.previews)
					.map_err(|_| refuse("invalid direct previews"))?,
				place: intent.direct_place().map_err(|error| refuse(&error.to_string()))?,
				number: self.number,
				..Default::default()
			};
			rooms_application::room::tail::direct(&mut rooms_glowcap::Arguments, &carried, &mut tail);
			args.extend(rooms_application::room::tail::reply_slot(
				None,
				&tail,
				Argument::Boolean(false),
			));
		}
		args.extend(
			intent
				.keep
				.as_slice()
				.iter()
				.map(|index| Argument::Integer((*index).into())),
		);
		let methods = [ReadMethod {
			verb: rooms_application::protocol_data::READ,
			results: &[],
		}];
		let interfaces = [ReadInterface { methods: &methods }];
		let mut copies = held.into_iter().flat_map(|held| &held.files);
		for (index, description) in intent.files.as_slice().iter().enumerate() {
			let file = description.file().map_err(|error| refuse(&error.to_string()))?;
			let reader = if self.elsewhere.serves(index) {
				let (copy, _) = copies
					.next()
					.ok_or_else(|| refuse("direct upload source is not held"))?;
				copy.into()
			} else {
				self.continuation
					.project_reads_copying(intent.target_count() + index, &interfaces, 0)?
					.into()
			};
			attachment::append(&mut rooms_glowcap::Arguments, &file, reader, &mut args);
		}
		let (index, verb) = match intent.upload {
			Kind::Post => {
				args.append(&mut tail);
				(0, rooms_application::direct::DM)
			}
			Kind::Refile(_) => (1, rooms_application::protocol_data::REFILE),
		};
		self.continuation.execute(index, verb, &args, self.reply_bytes)
	}
	fn settle(&mut self, settlement: Settlement) -> Result<Option<Ending>> {
		self.end(Ending::Settled(settlement))
	}
	fn end(&mut self, ending: Ending) -> Result<Option<Ending>> {
		self.phase = Phase::Finished;
		Ok(Some(ending))
	}
	/// Run the upload to its ending. `Ok(None)` means it had already ended. A
	/// copy that stops refuses the message, because nothing is sent before it
	/// completes. Only the wait for the sent line's answer can pause.
	pub async fn advance<P: Deadline + Tasks + Clone + 'static>(
		&mut self,
		platform: &P,
		held: &Held<P>,
	) -> Result<Option<Ending>> {
		self.reserve(held);
		match &self.phase {
			Phase::Refused(error) => {
				let refusal = Settlement::refused(error);
				return self.settle(refusal);
			}
			Phase::Lending => match self.start(None) {
				Ok(execution) => self.phase = Phase::Sending { execution, held: None },
				Err(error) => return self.settle(Settlement::refused(&error)),
			},
			_ => {}
		}
		// The copy stays in the phase across each wait, so a dropped observation
		// resumes it where it stopped.
		while let Phase::Copying(copy) = &mut self.phase {
			if copy.files.iter().any(|(_, progress)| !progress.complete()) {
				let round = Self::round(&self.host, &self.continuation, self.intent.target_count(), copy);
				let failure = match platform.within(FILL_ROUND_MS, round).await {
					Some(Ok(())) => continue,
					Some(Err(error)) => error,
					None => refuse(&format!(
						"a round of one piece of each file did not finish within {FILL_ROUND_MS} ms"
					)),
				};
				return self.settle(Settlement::refused(&failure));
			}
			let Phase::Copying(copy) = std::mem::replace(&mut self.phase, Phase::Finished) else {
				unreachable!("the phase was matched as copying")
			};
			match self.start(Some(&copy.reservation)) {
				Ok(execution) => {
					self.phase = Phase::Sending {
						execution,
						held: Some(copy.reservation),
					}
				}
				Err(error) => return self.settle(Settlement::refused(&error)),
			}
		}
		let Phase::Sending { execution, .. } = &mut self.phase else {
			return Ok(None);
		};
		let outcome = platform
			.within(OBSERVATION_MS, execution.completed())
			.await
			.ok_or_else(|| paused("upload observation deadline expired"))??;
		let Phase::Sending { held: copies, .. } = std::mem::replace(&mut self.phase, Phase::Finished) else {
			unreachable!("the phase was matched as sending")
		};
		// A line that was sent, or may have been, keeps its files readable. A
		// line that was not drops the reservation, which expires them.
		let ending = match outcome {
			EffectResult::Ready(value) => {
				let reply = if self.intent.upload == Kind::Post {
					Reply::Line
				} else {
					Reply::Acknowledgment
				};
				match Prepared::read(reply, &value, "", None) {
					Ok(Prepared::Complete(settlement)) => match Posted::read(settlement, reply) {
						Ok(posted) => Ending::Settled(posted.finish(None)),
						Err(cause) => Ending::Unresolved(cause),
					},
					Ok(_) => Ending::Unresolved(refuse("direct upload answer is not a settlement")),
					Err(cause) => Ending::Unresolved(cause),
				}
			}
			EffectResult::Unsent(error) => return self.settle(Settlement::refused(&error)),
			EffectResult::Unknown(error) if rooms_glowcap::client::binding_admission_refusal(&error).is_some() => {
				return self.settle(Settlement::refused(&error));
			}
			EffectResult::Unknown(cause) => Ending::Unresolved(cause),
			EffectResult::Pending => unreachable!("completed direct upload"),
		};
		if let Some(copies) = copies {
			held.keep(copies);
		}
		self.end(ending)
	}
}
