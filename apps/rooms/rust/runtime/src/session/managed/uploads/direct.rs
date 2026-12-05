//! Direct delivery lends exact sources through restricted shared read scopes.
use super::super::results::{Prepared, Settlement};
use super::*;
use glowcap::loam::{Continuation, EffectExecution, EffectResult, ReadInterface, ReadMethod};
use rooms_application::session::effect::Reply;

pub(in crate::session::managed) struct Pipeline {
	continuation: Continuation,
	intent: Intent,
	reply_bytes: usize,
	number: Option<rooms_application::room::message::LineId>,
	pending: Option<EffectExecution>,
	finished: bool,
}
impl Pipeline {
	pub fn new(
		continuation: Continuation,
		intent: Intent,
		reply_bytes: usize,
		number: Option<rooms_application::room::message::LineId>,
	) -> Self {
		Self {
			continuation,
			intent,
			reply_bytes,
			number,
			pending: None,
			finished: false,
		}
	}
	fn start(&self) -> Result<EffectExecution> {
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
			let reader = self
				.continuation
				.project_reads_copying(intent.target_count() + index, &interfaces, 0)?;
			attachment::append(&mut rooms_glowcap::Arguments, &file, reader.into(), &mut args);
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
	pub async fn advance(&mut self) -> Result<Option<Ending>> {
		if self.finished {
			return Ok(None);
		}
		if self.pending.is_none() {
			match self.start() {
				Ok(execution) => self.pending = Some(execution),
				Err(error) => {
					self.finished = true;
					return Ok(Some(Ending::Settled(Settlement::refused(&error))));
				}
			}
		}
		let outcome = self
			.pending
			.as_mut()
			.ok_or_else(|| refuse("direct upload execution is not retained"))?
			.completed()
			.await?;
		self.pending = None;
		self.finished = true;
		match outcome {
			EffectResult::Ready(value) => {
				let reply = if self.intent.upload == Kind::Post {
					Reply::Line
				} else {
					Reply::Acknowledgment
				};
				let settlement = match Prepared::read(reply, &value, "", None) {
					Ok(Prepared::Complete(settlement)) => settlement,
					Ok(_) => {
						return Ok(Some(Ending::Unresolved(refuse(
							"direct upload answer is not a settlement",
						))));
					}
					Err(cause) => return Ok(Some(Ending::Unresolved(cause))),
				};
				Ok(Some(match Posted::read(settlement, reply) {
					Ok(posted) => Ending::Settled(posted.finish(None)),
					Err(cause) => Ending::Unresolved(cause),
				}))
			}
			EffectResult::Unsent(error) => Ok(Some(Ending::Settled(Settlement::refused(&error)))),
			EffectResult::Unknown(error) if rooms_glowcap::client::binding_admission_refusal(&error).is_some() => {
				Ok(Some(Ending::Settled(Settlement::refused(&error))))
			}
			EffectResult::Unknown(cause) => Ok(Some(Ending::Unresolved(cause))),
			EffectResult::Pending => unreachable!("completed direct upload"),
		}
	}
}
