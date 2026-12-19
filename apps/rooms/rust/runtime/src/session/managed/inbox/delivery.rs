//! The three admission paths of an ordered inbox. A slow redemption
//! decision runs on its own queue, never in front of normal notifications.
use super::{Argument, Deadline, InboxOrigin, Live, Method, Pending, Result, Selection, Tasks, Workspace, loam};
use crate::session::managed::{authority, content, executor::Writer, recording};
use std::rc::Rc;

pub(super) async fn dispatch<P: Tasks + Deadline + Clone + 'static>(
	live: &Live,
	origin: &InboxOrigin,
	workspace: &Workspace<P>,
	platform: &P,
	request: &mut Pending,
	receive: &mut impl FnMut(
		&str,
		&[Argument],
		Option<glowcap::Session>,
		&InboxOrigin,
	) -> std::result::Result<Argument, String>,
) -> std::result::Result<Argument, String> {
	let writer = live.budget.writer.upgrade().ok_or("callback owner closed")?;
	let verb = request.method.name();
	match request.method {
		Method::Offer | Method::Retire => {
			return writer
				.receive_peer_update(origin, request.delivering.take(), verb, &request.args)
				.await
				.map_err(|error| error.to_string());
		}
		Method::ReadThread => {
			return current_direct_thread(&writer, origin, workspace, platform)
				.await
				.map_err(|error| error.to_string());
		}
		Method::Decision(_) => return Err("direct decision requires the continuation queue".into()),
		Method::Event(_) => {}
	}

	// Deliver synchronously after admission. A child line still belongs to
	// the original inbox, which can close while admission is in flight.
	let result = admit(&writer, origin, workspace, platform, request)
		.await
		.map_err(|error| error.to_string())
		.and_then(|destination| {
			if !origin.is_open() {
				return Err("Original callback owner has closed".into());
			}
			*origin.0.recording.borrow_mut() = destination;
			let result = receive(verb, &request.args, request.delivering.take(), origin);
			origin.0.recording.borrow_mut().take();
			result
		});
	if let Err(reason) = &result {
		writer.report(verb, &loam::refusal(reason));
	}
	result
}

async fn admit<P: Tasks + Deadline + Clone + 'static>(
	writer: &Rc<Writer>,
	origin: &InboxOrigin,
	workspace: &Workspace<P>,
	platform: &P,
	request: &Pending,
) -> Result<Option<crate::archive::session::Destination>> {
	match &origin.0.selected {
		Selection::Installed(selected) => {
			let inbox = &origin.0.installed;
			authority::retire(writer, workspace, selected, inbox, request.method.name(), &request.args).await?;
			recording::admit(writer, platform.clone(), workspace, selected, inbox).await
		}
		Selection::Discovery(selected) => workspace
			.owner_check_discovery(&writer.root()?, selected)
			.await
			.map(|()| None)
			.map_err(|error| loam::refusal(error.to_string())),
	}
}

/// Read the publication under the current exact callback and reciprocal route.
async fn current_direct_thread<P: Tasks + Deadline + Clone + 'static>(
	writer: &Writer,
	origin: &InboxOrigin,
	workspace: &Workspace<P>,
	platform: &P,
) -> Result<Argument> {
	let (selected, inbox) = origin
		.installed()
		.ok_or_else(|| loam::refusal("direct inbox is unavailable"))?;
	let selection = serde_json::to_string(selected).map_err(|_| loam::refusal("invalid direct inbox selection"))?;
	let args = [writer.root()?.into(), selection.into(), inbox.clone().into()];
	platform
		.within(rooms_application::room::authority::REQUEST_TIMEOUT_MS, async {
			writer
				.host
				.send(workspace.reference(), content::direct_thread::OWN, &args)
				.await
		})
		.await
		.ok_or_else(|| loam::refusal("direct thread admission did not answer"))?
}
