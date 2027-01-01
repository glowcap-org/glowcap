//! A public membership retains an exact publication, never a room-name lookup.
use super::{
	selection::{self, Selected},
	*,
};
use rooms_application::directory::creation;

pub(in crate::server) fn subscribe_publication(
	shared: &Shared,
	connection: u64,
	args: &[Argument],
) -> Result<Argument, String> {
	// The publication, then what the room's own `subscribe` takes.
	let Some((Argument::String(publication), subscription)) = args.split_first() else {
		return Err("subscribePublication needs a publication, nickname, inbox capability, and join token".into());
	};
	let values: Vec<_> = subscription.iter().map(rooms_glowcap::Value).collect();
	let Some(rooms_application::room::join_token::Subscription { nick, rest: [], .. }) =
		rooms_application::room::join_token::subscription(&values)
	else {
		return Err("subscribePublication needs a publication, nickname, inbox capability, and join token".into());
	};
	if !rooms_application::fields::Text::<128, true>::accepts_utf16(publication.encode_utf16())
		|| !rooms_application::room::inbox::valid_nick(nick)
	{
		return Err("invalid public membership selection".into());
	}
	let mut state = shared.borrow_mut();
	match selection::saved(&mut state, connection, publication)? {
		Selected::Irc(publication) => {
			let session = selection::session(&state, connection)?;
			drop(state);
			super::super::irc::rooms::call(
				shared,
				&publication,
				rooms_application::room::policy::MembershipKind::Participant,
				connection,
				&session,
				SUBSCRIBE,
				&args[1..],
			)
		}
		Selected::Foreign(entrance) => {
			// The source retains its actual entrance and settles the original
			// answer through the bounded server work queue. No second directory
			// selection is made after a wait, and the source still authorizes
			// subscription itself.
			let seat = state.reserve()?;
			state.admit_join(connection, publication)?;
			let host = state.host.clone();
			let subscription = args[1..].to_vec();
			super::super::answer::later(&state, seat, creation::SUBSCRIBE_PUBLICATION, async move {
				host.send(&entrance, SUBSCRIBE, &subscription)
					.await
					.map_err(super::super::answer::relayed_refusal)
			})
		}
		Selected::Local(entrance) => {
			let session = selection::session(&state, connection)?;
			subscribe(shared, &mut state, connection, &session, &entrance, &args[1..])
		}
	}
}
/// A directory's `leavePublication(publication, join)`: the leave for a
/// seat a `subscribePublication` took, sent to the directory that took the
/// join. It ends the seat the same way the room's own entrance does,
/// wherever the publication's room is held. It is cleanup, so the directory
/// root charges it as such and no ingress limit refuses it.
pub(in crate::server) fn leave_publication(
	shared: &Shared,
	connection: u64,
	args: &[Argument],
) -> Result<Argument, String> {
	use rooms_application::room::join_token;
	let values: Vec<_> = args.iter().map(rooms_glowcap::Value).collect();
	let (publication, join) = join_token::publication_leave(&values).ok_or(join_token::LEAVE_PUBLICATION_SHAPE)?;
	let mut state = shared.borrow_mut();
	match selection::select(&state, selection::By::Publication(publication))? {
		Selected::Irc(publication) => {
			let session = selection::session(&state, connection)?;
			drop(state);
			super::super::irc::rooms::call(
				shared,
				&publication,
				rooms_application::room::policy::MembershipKind::Participant,
				connection,
				&session,
				LEAVE,
				&[join.as_str().into()],
			)
		}
		Selected::Foreign(entrance) => {
			// The relayed join took its seat over this server's own
			// connection, so the relayed leave ends it there by its token.
			let seat = state.reserve()?;
			let host = state.host.clone();
			super::super::answer::later(&state, seat, creation::LEAVE_PUBLICATION, async move {
				host.send(&entrance, LEAVE, &[join.as_str().into()])
					.await
					.map_err(super::super::answer::relayed_refusal)
			})
		}
		Selected::Local(entrance) => super::leave_seat(&mut state, connection, &entrance, &join),
	}
}
