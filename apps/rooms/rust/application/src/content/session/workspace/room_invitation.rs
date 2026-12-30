//! File an actual entrance received over a direct conversation among the
//! invitations. A repeated activity token is a replay.
use super::*;

pub struct RoomInvitation {
	pub id: Id,
	pub name: Text<32, true>,
	pub access: custody::FieldKey<custody::RoomAccess>,
	pub source: custody::FieldKey<custody::SessionAccess>,
}
impl RoomInvitation {
	pub fn stage(&self, intent: &mut Intent, direct: &Id, directory: &Id) -> Result<(), &'static str> {
		let dm = intent
			.conversations
			.as_slice()
			.iter()
			.find_map(|row| match row {
				Conversation::Direct(dm) if &dm.id == direct && &dm.directory == directory && !dm.closed => Some(dm),
				_ => None,
			})
			.ok_or("the original direct conversation is no longer open")?;
		if intent.conversations.as_slice().iter().any(|row| row.id() == &self.id) {
			return Ok(());
		}
		if let Some(inv) = intent.invitations.as_slice().iter().find(|inv| inv.id == self.id) {
			if inv.directory != *directory
				|| inv.authority != InvitationAuthority::RoomAccess(self.access)
				|| inv.source != Some(self.source)
			{
				return Err("the retained invitation has different authority");
			}
			return Ok(());
		}
		intent
			.invitations
			.try_push(Invitation {
				id: self.id.clone(),
				directory: directory.clone(),
				authority: InvitationAuthority::RoomAccess(self.access),
				source: Some(self.source),
				label: Field::new(self.name.text().clone()).ok_or("invalid room label")?,
				from: Field::new(dm.peer.text().clone()).ok_or("invalid direct peer")?,
			})
			.map_err(|_| "workspace invitations are full")
	}
}
