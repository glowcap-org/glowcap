//! A public membership retains an exact publication, never a room-name lookup.
use super::{
	selection::{self, Selected},
	*,
};

pub(in crate::server) fn subscribe_publication(
	shared: &Shared,
	connection: u64,
	args: &[Argument],
) -> Result<Argument, String> {
	let [
		Argument::String(publication),
		Argument::String(nick),
		Argument::Reference(_),
	] = args
	else {
		return Err("subscribePublication needs a publication, nickname and inbox capability".into());
	};
	if !rooms_application::fields::Text::<128, true>::accepts_utf16(publication.encode_utf16())
		|| rooms_application::room::inbox::requested_nick(nick).is_err()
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
			// A room seats one membership per connection, so a subscription sent
			// from here would give every reader the same seat. The reader
			// subscribes at the room's own entrance instead.
			state.admit_join(connection, publication)?;
			Ok(Argument::Reference(entrance))
		}
		Selected::Local(entrance) => {
			let session = selection::session(&state, connection)?;
			subscribe(shared, &mut state, connection, &session, &entrance, &args[1..])
		}
	}
}
