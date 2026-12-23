//! Direct delivery sends each file's reader with its line. A source this
//! process serves is lent through a restricted shared read scope and nothing
//! is copied. A source another process serves is copied into the session's
//! hold first, because that process may leave once its send settles.
use super::super::results::{Prepared, Settlement};
use super::held::{Bytes, Held, Kept, Reservation};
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

/// One file being copied into the hold.
struct Copy {
	/// The file's place in the message.
	index: usize,
	root: Ref,
	bytes: Bytes,
	progress: UploadProgress,
}
/// A message's copies in file order, and the room they take in the hold. A
/// message whose files this process serves has neither.
#[derive(Default)]
struct Fill {
	copies: Vec<Copy>,
	reservation: Option<Reservation>,
}
enum Phase {
	Admitted,
	/// The hold has no room for the files.
	Refused(glowcap::Error),
	/// Nothing is sent yet, so a failed copy refuses the message whole.
	Copying(Fill),
	/// The line is dispatched, and `kept` names its copies in the hold.
	Sending {
		execution: EffectExecution,
		kept: Option<Kept>,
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
			Ok(fill) => {
				let copies = fill.copies.iter().map(|copy| (copy.index, copy.root.clone())).collect();
				self.phase = Phase::Copying(fill);
				copies
			}
			Err(error) => {
				self.phase = Phase::Refused(error);
				Vec::new()
			}
		}
	}
	fn fill<P: Deadline + Tasks + Clone + 'static>(&self, held: &Held<P>) -> Result<Fill> {
		let mut remote = Vec::new();
		let mut progress = Vec::new();
		for (index, description) in self.intent.files.as_slice().iter().enumerate() {
			if !self.elsewhere.serves(index) {
				continue;
			}
			let file = description.file().map_err(|error| refuse(&error.to_string()))?;
			progress.push((
				index,
				UploadProgress::new(file.size()).map_err(|error| refuse(&error.to_string()))?,
			));
			remote.push(file);
		}
		if remote.is_empty() {
			return Ok(Fill::default());
		}
		let reservation = held.reserve(&self.host, &remote)?;
		let copies = progress
			.into_iter()
			.zip(&reservation.files)
			.map(|((index, progress), (root, bytes))| Copy {
				index,
				root: root.clone(),
				bytes: bytes.clone(),
				progress,
			})
			.collect();
		Ok(Fill {
			copies,
			reservation: Some(reservation),
		})
	}
	/// One chunk of every unfinished file, read from its source into its copy.
	/// Every chunk but a file's last is whole. A source that answered with
	/// less could hold this job's seat and the hold's room for as long as it
	/// liked, so it is refused.
	async fn round(host: &Host, continuation: &Continuation, source_start: usize, copies: &mut [Copy]) -> Result<()> {
		for copy in copies.iter_mut().filter(|copy| !copy.progress.complete()) {
			let whole = files::CHUNK_BYTES.min(copy.progress.remaining());
			let chunk = read_chunk(host, continuation, source_start + copy.index, &mut copy.progress).await?;
			if chunk.len() != whole {
				return Err(refuse("upload source returned a short chunk"));
			}
			copy.progress
				.acknowledge()
				.map_err(|_| refuse("upload source returned an invalid chunk"))?;
			copy.bytes.borrow_mut().extend_from_slice(&chunk);
		}
		Ok(())
	}
	fn start(&self, copies: &[Copy]) -> Result<EffectExecution> {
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
		for (index, description) in intent.files.as_slice().iter().enumerate() {
			let file = description.file().map_err(|error| refuse(&error.to_string()))?;
			let reader = if let Some(copy) = copies.iter().find(|copy| copy.index == index) {
				(&copy.root).into()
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
	/// A line that was not sent gives its copies up.
	fn unsent<P: Deadline + Tasks + Clone + 'static>(
		&mut self,
		held: &Held<P>,
		kept: Option<Kept>,
		error: &glowcap::Error,
	) -> Result<Option<Ending>> {
		if let Some(kept) = kept {
			held.forget(kept);
		}
		self.settle(Settlement::refused(error))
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
		if let Phase::Refused(error) = &self.phase {
			let refusal = Settlement::refused(error);
			return self.settle(refusal);
		}
		// The copy stays in the phase across each wait, so a dropped observation
		// resumes it where it stopped.
		while let Phase::Copying(fill) = &mut self.phase {
			if fill.copies.iter().any(|copy| !copy.progress.complete()) {
				let round = Self::round(
					&self.host,
					&self.continuation,
					self.intent.target_count(),
					&mut fill.copies,
				);
				let failure = match platform.within(FILL_ROUND_MS, round).await {
					Some(Ok(())) => continue,
					Some(Err(error)) => error,
					None => refuse(&round_overran()),
				};
				return self.settle(Settlement::refused(&failure));
			}
			let Phase::Copying(fill) = std::mem::replace(&mut self.phase, Phase::Finished) else {
				unreachable!("the phase was matched as copying")
			};
			match self.start(&fill.copies) {
				// The line may arrive from here on, so its files are kept from
				// here on, whatever becomes of this job.
				Ok(execution) => {
					self.phase = Phase::Sending {
						execution,
						kept: fill.reservation.map(|reservation| held.keep(reservation)),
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
		let Phase::Sending { kept, .. } = std::mem::replace(&mut self.phase, Phase::Finished) else {
			unreachable!("the phase was matched as sending")
		};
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
			EffectResult::Unsent(error) => return self.unsent(held, kept, &error),
			EffectResult::Unknown(error) if rooms_glowcap::client::binding_admission_refusal(&error).is_some() => {
				return self.unsent(held, kept, &error);
			}
			EffectResult::Unknown(cause) => Ending::Unresolved(cause),
			EffectResult::Pending => unreachable!("completed direct upload"),
		};
		self.end(ending)
	}
}
