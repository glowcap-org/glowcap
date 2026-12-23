//! Direct delivery sends each file's reader with its line. A source this
//! process serves is lent through a restricted shared read scope and nothing
//! is copied. A source another process serves is copied into the session's
//! hold first, because that process may leave once its send settles.
use super::super::results::{Prepared, Settlement};
use super::held::{FileCopy, Held, Kept, Reservation};
use super::*;
use crate::session::managed::executor::paused;
use glowcap::{
	Host,
	loam::{Continuation, EffectExecution, EffectResult, ReadInterface, ReadMethod},
};
use rooms_application::{content::session::effects::direct_copy_ms, files, session::effect::Reply};
use rooms_glowcap::client::{Deadline, Tasks};

enum Phase {
	/// Nothing is sent yet, so a failed copy refuses the message whole. A
	/// message whose files this process serves reserved nothing.
	Copying(Option<Reservation>),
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
	phase: Phase,
}
impl Pipeline {
	/// Reserve the hold's room for the files `elsewhere` names.
	pub fn new<P: Deadline + Tasks + Clone + 'static>(
		host: Host,
		continuation: Continuation,
		intent: Intent,
		reply_bytes: usize,
		number: Option<rooms_application::room::message::LineId>,
		elsewhere: Elsewhere,
		held: &Held<P>,
	) -> Result<Self> {
		let files = intent
			.files
			.as_slice()
			.iter()
			.enumerate()
			.filter(|(index, _)| elsewhere.serves(*index))
			.map(|(index, description)| Ok((index, description.file().map_err(|error| refuse(&error.to_string()))?)))
			.collect::<Result<Vec<_>>>()?;
		let reservation = if files.is_empty() {
			None
		} else {
			Some(held.reserve(&host, &files)?)
		};
		Ok(Self {
			host,
			continuation,
			intent,
			reply_bytes,
			number,
			phase: Phase::Copying(reservation),
		})
	}
	/// The files being copied, until the line is sent.
	pub fn copies(&self) -> &[FileCopy] {
		match &self.phase {
			Phase::Copying(Some(reservation)) => &reservation.copies,
			_ => &[],
		}
	}
	/// Read each file from its source into its copy, a chunk at a time, in
	/// the time its remaining bytes are allowed. A source answers a read
	/// within one observation, with exactly the bytes asked for. The bytes
	/// stay in the phase, so a dropped wait resumes the copy where it stopped.
	async fn copy<P: Deadline>(&self, platform: &P) -> Result<()> {
		let copies = self.copies();
		let remaining = copies.iter().map(|copy| copy.size - copy.bytes.borrow().len()).sum();
		let reads = async {
			for copy in copies {
				loop {
					let written = copy.bytes.borrow().len();
					if written == copy.size {
						break;
					}
					let length = files::CHUNK_BYTES.min(copy.size - written);
					let source = self.intent.target_count() + copy.index;
					let read = read_chunk(&self.host, &self.continuation, source, written, length);
					let mut chunk = platform
						.within(OBSERVATION_MS, read)
						.await
						.ok_or_else(|| refuse("the sender stopped answering while the session copied its files"))??;
					if crate::session::fault::shortens_direct_copy() {
						chunk.pop();
					}
					if chunk.len() != length {
						return Err(refuse("upload source returned a piece of the wrong length"));
					}
					copy.bytes.borrow_mut().extend_from_slice(&chunk);
				}
			}
			Ok(())
		};
		let copied = if crate::session::fault::expires_direct_copy() {
			None
		} else {
			platform.within(direct_copy_ms(remaining), reads).await
		};
		copied.unwrap_or_else(|| {
			Err(refuse(
				"the session did not finish copying the files in the time their size allows",
			))
		})
	}
	fn start(&self) -> Result<EffectExecution> {
		let copies = self.copies();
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
		if matches!(self.phase, Phase::Copying(_)) {
			let started = match self.copy(platform).await {
				Ok(()) => self.start(),
				Err(error) => Err(error),
			};
			let Phase::Copying(reservation) = std::mem::replace(&mut self.phase, Phase::Finished) else {
				unreachable!("the phase was matched as copying")
			};
			self.phase = match started {
				// The line may arrive from here on, so its files are kept from
				// here on, whatever becomes of this job.
				Ok(execution) => Phase::Sending {
					execution,
					kept: reservation.map(|reservation| held.keep(reservation)),
				},
				Err(error) => return self.settle(Settlement::refused(&error)),
			};
		}
		let Phase::Sending { execution, kept } = &mut self.phase else {
			return Ok(None);
		};
		let kept = *kept;
		let observed = (self.intent.upload == Kind::Post).then_some(crate::session::fault::Observed::Line);
		let waited = if crate::session::fault::expires_observation(observed) {
			None
		} else {
			platform.within(OBSERVATION_MS, execution.completed()).await
		};
		let outcome = waited.ok_or_else(|| paused("upload observation deadline expired"))??;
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
