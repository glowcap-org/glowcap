//! The live runner decides private continuation requests from its workspace.
use super::{
	Env,
	deliver::within,
	feed::{DirectEnqueueError, HOSTING_DEADLINE, Slot},
};
use crate::bot::rooms::{DirectCall, DirectWork, Handle, Rooms, Scope, Transcript, TranscriptChange};
use futures_util::{StreamExt, stream::FuturesUnordered};
use rooms_application::content::session::records::continuation::Watch;
use rooms_glowcap::client::direct::continuation::{ContinuationReply, ProcessRequest, Settlement, Verb};
use std::convert::Infallible;

const MAX_IN_FLIGHT: usize = 8;

pub async fn run<R: Rooms>(env: &Env<'_, R>) -> Infallible {
	let mut pending = FuturesUnordered::new();
	loop {
		tokio::select! {
			Some(()) = pending.next(), if !pending.is_empty() => {},
			job = env.rooms.next_direct_work(), if pending.len() < MAX_IN_FLIGHT => pending.push(work(env, job)),
		}
	}
}

async fn work<R: Rooms>(env: &Env<'_, R>, job: DirectWork) {
	match job {
		DirectWork::Call(call) => handle(env, call).await,
		DirectWork::Retire(request) => {
			if within(HOSTING_DEADLINE, env.rooms.retire_direct_continuation(request))
				.await
				.is_err()
			{
				env.store.log("a direct continuation retirement went unacknowledged");
			}
		}
	}
}

async fn handle<R: Rooms>(env: &Env<'_, R>, call: DirectCall) {
	let destination = within(HOSTING_DEADLINE, env.rooms.direct_destination(&call)).await;
	let DirectCall {
		handle,
		request,
		mut reply,
	} = call;
	let outcome = match destination {
		Ok(destination) => decide(env, handle, request, destination).await,
		Err(_) => Err("the replacement direct route is unavailable"),
	};
	let settled = match outcome {
		Ok(outcome) => reply.fulfill(&outcome.argument()),
		Err(reason) => reply.break_with(reason),
	};
	if let Err(error) = settled {
		env.store.log(&format!("settling a direct turn continuation: {error}"));
	}
}

async fn decide<R: Rooms>(
	env: &Env<'_, R>,
	handle: Handle,
	request: ProcessRequest,
	destination: Scope,
) -> Result<ContinuationReply, &'static str> {
	let answer = |settlement| {
		Ok(ContinuationReply {
			settlement,
			watch: None,
		})
	};
	let feed = env.feeds.borrow().values().find_map(|slot| match slot {
		Slot::Feed(feed) if feed.feeds(handle) => Some(feed.clone()),
		_ => None,
	});
	let Some(feed) = feed else {
		return answer(Settlement::Retired);
	};
	let verify = request.verb == Verb::Verify;
	let receipt = match feed.direct_command(verify, request.redemption, destination.clone()) {
		Ok(receipt) => receipt,
		Err(DirectEnqueueError::Retired) => return answer(Settlement::Retired),
		Err(DirectEnqueueError::Busy) => return Err("the direct continuation is busy"),
	};
	let settlement = tokio::time::timeout(HOSTING_DEADLINE, receipt)
		.await
		.map_err(|_| "the direct continuation did not settle")?
		.map_err(|_| "the direct continuation stopped waiting")?
		.map_err(|_| "the direct continuation was refused")?;
	let Settlement::Accepted(generation) = settlement else {
		return answer(settlement);
	};
	if verify {
		return answer(settlement);
	}
	if !feed.direct_recipient(&destination, generation) {
		return Err("the direct continuation changed");
	}
	// The replacement may follow this turn without reaching its old session.
	within(
		HOSTING_DEADLINE,
		env.rooms.change::<Transcript>(handle, &TranscriptChange::Within(None)),
	)
	.await
	.map_err(|_| "the continued transcript is unavailable")?;
	if !feed.direct_recipient(&destination, generation) {
		return Err("the direct continuation changed");
	}
	let watch = Watch::new(feed.link().link().to_owned()).ok_or("invalid continued transcript")?;
	Ok(ContinuationReply {
		settlement,
		watch: Some(watch),
	})
}
