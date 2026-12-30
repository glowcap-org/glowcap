//! A bounded directory reader over its original managed workspace source.
use super::*;
use rooms_application::{
	directory,
	room::{authority, membership::Identity, policy::MembershipKind},
};

pub struct DirectoryReader<D> {
	caller: Caller<D>,
	reference: Ref,
}
impl<D: Deadline + Clone> Workspace<D> {
	/// Request fresh directory snapshots after an activity gap. The owner retires
	/// and drains existing discovery observers. Membership admission is preserved.
	pub async fn resynchronize_discovery(&self) -> Result<(), Error> {
		let reply = self
			.caller
			.call(
				&self.reference,
				"resynchronize-discovery",
				&[],
				"discovery resynchronization did not answer",
			)
			.await?;
		if reply != Argument::Void {
			return Err(loam::refusal("invalid discovery resynchronization acknowledgment").into());
		}
		Ok(())
	}
	pub async fn check_discovery(&self, selected: &workspace::DiscoverySelection) -> Result<(), Error> {
		self.check_discovery_at(selected, None).await
	}
	/// The private witness reserves admission for an already installed observer.
	pub async fn owner_check_discovery(
		&self,
		owner: &Ref,
		selected: &workspace::DiscoverySelection,
	) -> Result<(), Error> {
		self.check_discovery_at(selected, Some(owner)).await
	}
	async fn check_discovery_at(
		&self,
		selected: &workspace::DiscoverySelection,
		owner: Option<&Ref>,
	) -> Result<(), Error> {
		let encoded = serde_json::to_string(selected).map_err(|_| loam::refusal("invalid discovery selection"))?;
		let args = [
			owner.map_or(Argument::Void, |owner| owner.clone().into()),
			rooms_application::content::session::continuing::Method::CheckDiscovery
				.wire()
				.into(),
			encoded.into(),
		];
		let (method, args) = if owner.is_some() {
			("continue-workspace", &args[..])
		} else {
			("check-discovery", &args[2..])
		};
		let reply = self
			.caller
			.call(&self.reference, method, args, "discovery admission did not answer")
			.await?;
		if reply != Argument::Void {
			return Err(loam::refusal("invalid discovery admission acknowledgment").into());
		}
		Ok(())
	}
	pub async fn directory_reader(&self, id: &str) -> Result<DirectoryReader<D>, Error> {
		if !rooms_application::fields::Text::<1024, true>::accepts_utf16(id.encode_utf16()) {
			return Err(loam::refusal("invalid directory row identity").into());
		}
		let reference = self.reader("directory-reader", &[id.into()]).await?;
		Ok(DirectoryReader {
			caller: self.caller.clone(),
			reference,
		})
	}
}
/// Which room `room`, a seat or a way in, belongs to.
pub(super) async fn identified<D: Deadline>(caller: &Caller<D>, room: &Ref) -> Result<Identity, Error> {
	let reply = caller
		.call(
			room,
			authority::MANAGED_IDENTITY,
			&[],
			"the room did not say which room it is",
		)
		.await?;
	let reply = crate::Value(&reply);
	Identity::new(authority::management_identity(&reply)?.into()).ok_or_else(|| authority::Refusal::Identity.into())
}
/// The seat `entrance` offers whoever takes it.
pub(super) async fn offered<D: Deadline>(caller: &Caller<D>, entrance: &Ref) -> Result<MembershipKind, Error> {
	let reply = caller
		.call(
			entrance,
			rooms_application::room::queries::OFFERS,
			&[],
			"the room did not say what this way in offers",
		)
		.await?;
	reply
		.as_str()
		.and_then(MembershipKind::parse)
		.ok_or_else(|| loam::refusal("the room answered an unknown membership").into())
}
impl<D: Deadline> DirectoryReader<D> {
	/// Resolve public names, including dormant managed rooms. The ordinary list
	/// describes occupancy and cannot prove a durable name is unclaimed.
	pub async fn named_rooms(&self, name: &str) -> Result<Vec<directory::RoomInfo>, Error> {
		if !rooms_application::fields::Text::<32, true>::accepts_utf16(name.encode_utf16()) {
			return Err(loam::refusal("invalid public room name").into());
		}
		let reply = self.call(directory::NAMED, &[name.into()]).await?;
		Ok(directory::rooms(&crate::Value(&reply))?)
	}
	/// Which room `publication` lists, as its manager identity. The entrance
	/// read here answers that one question and lets nobody in.
	pub async fn publication_identity(&self, publication: &str) -> Result<Identity, Error> {
		identified(&self.caller, &self.publication_entrance(publication).await?).await
	}
	/// The seat `publication` offers whoever enters by its name.
	pub async fn publication_offers(&self, publication: &str) -> Result<MembershipKind, Error> {
		offered(&self.caller, &self.publication_entrance(publication).await?).await
	}
	async fn publication_entrance(&self, publication: &str) -> Result<Ref, Error> {
		let entrance = self
			.call(directory::creation::ENTER_PUBLICATION, &[publication.into()])
			.await?;
		let Argument::Reference(entrance) = entrance else {
			return Err(directory::Error::Capability.into());
		};
		Ok(entrance)
	}
	/// One page of the live rooms. Pass nothing for the first page and the
	/// page's `next` for the one after it.
	pub async fn list(&self, after: Option<&directory::Cursor>) -> Result<directory::Page, Error> {
		let reply = self
			.call(directory::LIST, &crate::client::directory::cursor_args(after))
			.await?;
		Ok(directory::page(&crate::Value(&reply))?)
	}
	pub async fn advertised_location(&self) -> Result<String, Error> {
		let reply = self.call(directory::creation::LOCATION, &[]).await?;
		let Argument::String(location) = reply else {
			return Err(directory::Error::Location.into());
		};
		if location.is_empty() || location.len() > 16384 {
			return Err(directory::Error::Location.into());
		}
		// The directory protocol advertises a TCP designator to baseline
		// callers and a full locator URI for other transports.
		crate::routes::Address::directory(&location)
			.map_err(Error::Binding)?
			.ok_or(directory::Error::Location)?;
		Ok(location)
	}
	pub async fn member_registration(&self, peer: &str) -> Result<directory::registration::Id, Error> {
		if !rooms_application::room::inbox::valid_nick(peer) {
			return Err(directory::registration::Error::Peer.into());
		}
		let reply = self.call(directory::registration::MEMBER, &[peer.into()]).await?;
		Ok(directory::registration::Id::parse(reply.as_str().unwrap_or(""))?)
	}
	async fn call(&self, verb: &'static str, args: &[Argument]) -> Result<Argument, Error> {
		self.caller
			.call(&self.reference, verb, args, "the directory reader did not answer")
			.await
	}
}
