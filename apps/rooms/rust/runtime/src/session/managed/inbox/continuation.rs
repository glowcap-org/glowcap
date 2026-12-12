//! Keep slow issuer decisions independent from the direct inbox's ordinary
//! messages and from the root writer. Each installed direct inbox holds two
//! queued decisions and one active decision under shared callback custody.
use super::{Live, Pending, resolve};
use glowcap::{Argument, loam};
pub(super) use rooms_glowcap::client::direct::continuation::{RETIRE, Verb};
use rooms_glowcap::client::{
	Deadline,
	direct::continuation::{
		OFFER, OFFER_ARG_COUNT, OFFER_MATERIAL_BYTES, REDEMPTION_ARG_COUNT, REDEMPTION_MATERIAL_BYTES,
		RETIRE_ARG_COUNT, RETIRE_MATERIAL_BYTES,
	},
};
use std::{cell::RefCell, rc::Rc};
use tokio::sync::{mpsc, watch};

const QUEUED_DECISIONS: usize = 2;

pub(super) fn queue(direct: bool) -> (Option<mpsc::Sender<Pending>>, Option<mpsc::Receiver<Pending>>) {
	if direct {
		let (sender, receiver) = mpsc::channel(QUEUED_DECISIONS);
		(Some(sender), Some(receiver))
	} else {
		(None, None)
	}
}

pub(super) fn receives_update(verb: &str) -> bool {
	matches!(verb, OFFER | RETIRE)
}

pub(super) fn check_wire(verb: &str, args: &[Argument], bytes: usize) -> Result<(), String> {
	let (count, material) = if verb == OFFER {
		(OFFER_ARG_COUNT, OFFER_MATERIAL_BYTES)
	} else if verb == RETIRE {
		(RETIRE_ARG_COUNT, RETIRE_MATERIAL_BYTES)
	} else if Verb::named(verb).is_some() {
		(REDEMPTION_ARG_COUNT, REDEMPTION_MATERIAL_BYTES)
	} else {
		return Ok(());
	};
	if args.len() != count || bytes > size_of::<Pending>() + count * size_of::<Argument>() + material {
		return Err("direct continuation exceeds its wire bound".into());
	}
	Ok(())
}

pub(super) struct Worker {
	requests: Option<mpsc::Receiver<Pending>>,
	stopping: watch::Receiver<bool>,
	receiving: Rc<Live>,
	origin: super::InboxOrigin,
	failures: Rc<RefCell<Option<glowcap::Error>>>,
}

impl Worker {
	pub(super) fn new(
		requests: Option<mpsc::Receiver<Pending>>,
		stopping: watch::Receiver<bool>,
		receiving: Rc<Live>,
		origin: super::InboxOrigin,
		failures: Rc<RefCell<Option<glowcap::Error>>>,
	) -> Self {
		Self {
			requests,
			stopping,
			receiving,
			origin,
			failures,
		}
	}

	pub(super) async fn run<P: Deadline>(mut self, platform: P) {
		let Some(mut requests) = self.requests.take() else {
			return;
		};
		let closed = "Session inbox owner has closed";
		while !self.receiving.closed.get() {
			let mut request = tokio::select! {
				biased;
				_ = self.stopping.changed() => break,
				request = requests.recv() => match request { Some(request) => request, None => break },
			};
			let decision = async {
				let verb =
					Verb::named(request.verb).ok_or_else(|| loam::refusal("unknown direct continuation operation"))?;
				let writer = self
					.receiving
					.budget
					.writer
					.upgrade()
					.ok_or_else(|| loam::refusal("callback owner closed"))?;
				writer
					.receive_redemption(&platform, &self.origin, request.delivering.take(), verb, &request.args)
					.await
			};
			let result = tokio::select! {
				biased;
				_ = self.stopping.changed() => {
					resolve(&mut request, Err(closed.into()), &self.failures);
					break;
				},
				result = decision => result,
			};
			resolve(&mut request, result.map_err(|error| error.to_string()), &self.failures);
		}
		requests.close();
		while let Some(mut request) = requests.recv().await {
			resolve(&mut request, Err(closed.into()), &self.failures);
		}
	}
}
