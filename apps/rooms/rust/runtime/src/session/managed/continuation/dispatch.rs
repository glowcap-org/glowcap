//! A reciprocal peer asks the process that issued this exact turn. The
//! workspace writer serializes route admission and dispatch, then releases
//! before the process decides or updates its hosted transcript.
use super::{
	super::{
		InboxOrigin, State,
		content::direct_thread::authenticate_peer,
		live::{Front, Lookup},
	},
	Work, Writer, records, refuse,
};
use glowcap::{
	Argument, HostPromise, Result, Session,
	loam::{Call, Invocation},
};
use rooms_application::room::authority::REQUEST_TIMEOUT_MS;
use rooms_glowcap::client::{
	Deadline, Tasks,
	direct::continuation::{ContinuationReply, PROCESS_REQUEST, ProcessRequest, Redemption, Settlement, Verb},
};
use std::rc::Rc;

pub(in crate::session::managed) const LOOKUP: &str = "lookup-private-direct-continuation";
pub(in crate::session::managed) const HANDOFF: &str = "handoff-private-direct-continuation";

enum Phase {
	Lookup,
	Admitted(Rc<Front>),
	Prepared(Box<dyn FnOnce() -> Result<HostPromise>>),
	Retired,
}

pub(super) struct Pending {
	origin: InboxOrigin,
	sender: Session,
	verb: Verb,
	redemption: Option<Redemption>,
	phase: Phase,
}

impl Writer {
	pub(in crate::session::managed) async fn receive_redemption<P: Deadline>(
		&self,
		platform: &P,
		origin: &InboxOrigin,
		sender: Option<Session>,
		verb: Verb,
		args: &[Argument],
	) -> Result<Argument> {
		let (selected, inbox) = origin.installed().ok_or_else(|| refuse("direct inbox required"))?;
		let selection = serde_json::to_string(selected).map_err(|_| refuse("invalid direct inbox selection"))?;
		let sender = sender.ok_or_else(|| refuse("direct continuation requires a peer session"))?;
		let redemption = Redemption::decode(args).ok_or_else(|| refuse("invalid direct continuation operation"))?;
		let work = Work::Redemption(Box::new(Pending {
			origin: origin.clone(),
			sender,
			verb,
			redemption: Some(redemption),
			phase: Phase::Lookup,
		}));
		let delivered = {
			let _guard = self.mutation_guard().await;
			let waiting = self.continuation.submit(work)?;
			let args = [
				self.root()?.into(),
				selection.into(),
				inbox.clone().into(),
				waiting.number.into(),
			];
			self.host.send(origin.source(), LOOKUP, &args).await?;
			let process = {
				let mut pending = self.continuation.pending.borrow_mut();
				match &pending_redemption(&mut pending, waiting.number)?.phase {
					Phase::Admitted(front) => front.source.clone(),
					Phase::Retired => return Ok(Settlement::Retired.argument()),
					_ => return Err(refuse("direct continuation lookup was not observed")),
				}
			};
			self.host.send(&process, HANDOFF, &args).await?;
			let admit = {
				let mut pending = self.continuation.pending.borrow_mut();
				let phase = &mut pending_redemption(&mut pending, waiting.number)?.phase;
				match core::mem::replace(phase, Phase::Lookup) {
					Phase::Prepared(admit) => admit,
					Phase::Retired => return Ok(Settlement::Retired.argument()),
					_ => return Err(refuse("direct continuation handoff was not observed")),
				}
			};
			// Admit outside the Loam callback, which cannot re-enter the Host.
			// The writer remains held until the exact prepared call is admitted.
			admit()?
		};
		// The process may need the writer to finish the operation. A lost or
		// faulty reply leaves an uncertain handoff for the requester to verify.
		let reply = platform
			.within(REQUEST_TIMEOUT_MS, async { delivered.await })
			.await
			.and_then(|observed| observed.ok())
			.ok_or_else(|| refuse("direct continuation decision was not observed"))?;
		let settled =
			ContinuationReply::decode(&reply).ok_or_else(|| refuse("invalid direct continuation decision"))?;
		if verb == Verb::Verify && settled.watch.is_some() {
			return Err(refuse("direct continuation verification cannot carry a watch"));
		}
		Ok(reply)
	}
}

fn pending_redemption(pending: &mut Option<super::Pending>, number: i64) -> Result<&mut Pending> {
	let Some(Work::Redemption(redemption)) = pending
		.as_mut()
		.filter(|row| row.number == number)
		.and_then(|row| row.work.as_mut())
	else {
		return Err(refuse("direct continuation operation retired"));
	};
	Ok(redemption)
}

pub(in crate::session::managed) fn invoke_redemption<P: Tasks + Deadline + Clone + 'static>(
	owner: &Rc<State<P>>,
	call: &mut Call<'_>,
	input: Invocation<'_>,
) -> Result<Argument> {
	super::super::retained::authorize(input, &owner.writer.root()?)?;
	let [_, _, _, Argument::Integer(number)] = input.args else {
		return Err(refuse("direct continuation requires an installed callback"));
	};
	let mut waiting = owner.writer.continuation.pending.borrow_mut();
	let pending = pending_redemption(&mut waiting, *number)?;
	let actual = call.source()?;
	let expected = match (&pending.phase, input.verb) {
		(Phase::Lookup, LOOKUP) if actual == *pending.origin.source() => None,
		(Phase::Admitted(front), HANDOFF) if actual == front.source => Some(front),
		_ => return Err(refuse("direct continuation callback source changed")),
	};
	let metadata = records::metadata(input)?;
	let (direct, route, _) = authenticate_peer(owner, call, input, &metadata, &pending.origin, &pending.sender)?;
	let hosting = owner
		.live
		.borrow()
		.clone()
		.ok_or_else(|| refuse("direct continuation owner is unavailable"))?;
	let turn = pending
		.redemption
		.as_ref()
		.ok_or_else(|| refuse("direct continuation operation retired"))?
		.turn;
	pending.phase = match (hosting.direct_front(&turn), expected) {
		(Lookup::Retired, _) => Phase::Retired,
		(Lookup::Ready(front), None) => Phase::Admitted(front),
		(Lookup::Ready(front), Some(expected)) if Rc::ptr_eq(&front, expected) => {
			let request = ProcessRequest {
				verb: pending.verb,
				object: front.object,
				conversation: direct.id.clone(),
				route,
				redemption: pending
					.redemption
					.take()
					.ok_or_else(|| refuse("direct continuation operation retired"))?,
			};
			let args = request
				.arguments()
				.ok_or_else(|| refuse("invalid direct continuation destination"))?;
			let hosting = Rc::downgrade(&hosting);
			let host = owner.writer.host.clone();
			Phase::Prepared(Box::new(move || {
				let current = hosting.upgrade().is_some_and(
					|hosting| matches!(hosting.direct_front(&turn), Lookup::Ready(ready) if Rc::ptr_eq(&ready, &front)),
				);
				if !current {
					return Err(refuse("direct continuation owner is unavailable"));
				}
				host.send(&front.inbox, PROCESS_REQUEST, &args).into_admitted()
			}))
		}
		_ => return Err(refuse("direct continuation owner is unavailable")),
	};
	Ok(Argument::Void)
}
