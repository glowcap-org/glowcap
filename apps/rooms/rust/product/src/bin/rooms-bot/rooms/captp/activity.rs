//! Read one activity batch and resolve its room and direct-message context
//! from at most one snapshot of the same connection.
use super::{
	Attached, Batch, Cursor, RoomsError, Wait, direct_events,
	map::{self, Ask},
	names::{self, Names},
};
use rooms_services::session::attached;

impl Attached {
	pub(super) async fn read_activity(&self, after: &Cursor, wait: Wait) -> Result<Batch, RoomsError> {
		let live = self.live().await?;
		// An idle shared bot must be operable before anyone sends a message.
		// Poll once per attachment, then resume long reads even without a home.
		let first = self.shared && !live.read_home.get();
		let mut raw = match live.view.events(after.as_str(), !first && wait == Wait::Hold).await {
			Ok(raw) => raw,
			// A cursor does not outlive its session's run. Follow what the
			// restarted session reports now. Whatever it held between the last
			// read and the restart is gone, so the read is reported as a gap.
			Err(attached::Error::Stale) => {
				self.log
					.line("the session restarted. Reading its new activity from the start of this run");
				match live.view.events("", false).await {
					Ok(mut raw) => {
						raw.gap = true;
						raw
					}
					Err(cause) => return Err(self.failed(&live, cause, Ask::Read).await),
				}
			}
			Err(cause) => return Err(self.failed(&live, cause, Ask::Read).await),
		};
		live.presence.heard(&raw);
		let in_rooms = raw
			.events
			.iter()
			.any(|event| event.conversation.kind == attached::Kind::Room);
		let own_direct = crate::bot::direct_context::present(&self.root) && direct_events::own_line(&raw);
		let peers = direct_events::peers(&raw);
		let snapshot = if first || in_rooms || own_direct || !peers.is_empty() {
			match live.view.snapshot().await {
				Ok(snapshot) => Some(snapshot),
				Err(cause) => return Err(self.failed(&live, cause, Ask::Read).await),
			}
		} else {
			None
		};
		live.observe_home(snapshot.as_ref());
		live.read_home.set(true);
		if in_rooms && let Some(snapshot) = &snapshot {
			self.publications.observe(snapshot);
		}
		if direct_events::routes_changed(&raw)
			|| in_rooms
				&& snapshot.as_ref().is_some_and(|snapshot| {
					names::undeclared_room_name(snapshot.intent.conversations.as_slice()).is_some()
				}) {
			self.room_needs_kind.notify_one();
		}
		let mut scopes = std::collections::BTreeMap::new();
		if !peers.is_empty()
			&& let Some(before) = &snapshot
		{
			scopes = match direct_events::admitted(&live, before, &peers).await {
				Ok(scopes) => scopes,
				Err(cause) => return Err(self.failed(&live, cause, Ask::Read).await),
			};
		}
		raw.unavailable |= peers.len() != scopes.len();
		let names = snapshot.as_ref().map(Names::of).unwrap_or_default();
		map::batch(
			raw,
			&names,
			&scopes,
			snapshot
				.as_ref()
				.filter(|_| own_direct)
				.map(|snapshot| (live.grant.as_str(), snapshot)),
		)
	}
}
