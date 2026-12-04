//! A process hosts live objects in the session it holds an access to.
use super::*;
use crate::live::{self, FromProcess};
use rooms_application::live::{
	Held, Live, Share, hosted,
	hosting::{CallId, ObjectId, ShareId},
};

/// One process's hosting in a session.
pub struct Hosting<D> {
	caller: Caller<D>,
	reference: Ref,
}
impl<D: Deadline + Clone> Workspace<D> {
	/// Host live objects in this session under this access, which hosts one
	/// process. The session sends each call of a control to `inbox` as
	/// `live::CALL`. The hosting lasts as the access and this connection to
	/// the session do.
	pub async fn live_hosting(&self, inbox: &Ref) -> Result<Hosting<D>, Error> {
		let hosting = Hosting {
			caller: self.caller.clone(),
			reference: self.reader(live::HOSTING, &[]).await?,
		};
		hosting.ask(&FromProcess::Attach { inbox }).await?;
		Ok(hosting)
	}
}
impl<D: Deadline> Hosting<D> {
	async fn ask(&self, asked: &FromProcess<'_>) -> Result<Argument, Error> {
		let (verb, args) = asked.write();
		let unanswered = "the session did not answer its live host";
		self.caller.call(&self.reference, verb, &args, unanswered).await
	}
	/// Open an object from a whole state of its kind, alone or under a
	/// number an object this process opened names.
	pub async fn open<S: Live>(&self, state: &S, under: Option<(ObjectId, Held)>) -> Result<ObjectId, Error> {
		let state = &hosted::state(state).map_err(|refused| loam::refusal(refused.to_string()))?;
		let kind = S::KIND;
		let answer = self.ask(&FromProcess::Open { kind, state, under }).await?;
		live::read_opened(&answer).map_err(|invalid| loam::refusal(invalid.to_string()).into())
	}
	pub async fn change<S: Live>(&self, object: ObjectId, change: &S::Change) -> Result<(), Error> {
		let change = &hosted::change::<S>(change).map_err(|refused| loam::refusal(refused.to_string()))?;
		self.ask(&FromProcess::Change { object, change }).await.map(drop)
	}
	pub async fn withdraw(&self, object: ObjectId) -> Result<(), Error> {
		self.ask(&FromProcess::Withdraw { object }).await.map(drop)
	}
	/// Name `target` by a number `object` names, both opened by this
	/// process, so a share of `object` reaches `target` by it.
	pub async fn link(&self, object: ObjectId, held: Held, target: ObjectId) -> Result<(), Error> {
		self.ask(&FromProcess::Link { object, held, target }).await.map(drop)
	}
	/// Share an object. The answer is the share and the name its link is
	/// made of, beside the locator this process reached the session by. A
	/// share `named` by a secret keeps one link for it: a later share with
	/// the same name replaces it under that link.
	pub async fn share(
		&self,
		object: ObjectId,
		shown: Share,
		named: Option<&[u8; live::NAME_BYTES]>,
	) -> Result<(ShareId, String), Error> {
		let answer = self.ask(&FromProcess::Share { object, shown, named }).await?;
		let read = live::read_shared(&answer).map(|(share, name)| (share, name.to_owned()));
		read.map_err(|invalid| loam::refusal(invalid.to_string()).into())
	}
	pub async fn unshare(&self, share: ShareId) -> Result<(), Error> {
		self.ask(&FromProcess::Unshare { share }).await.map(drop)
	}
	/// Answer a call with its outcome in the kind's encoding, or with the
	/// one plain line that refuses it.
	pub async fn settle(&self, call: CallId, outcome: Result<&[u8], &str>) -> Result<(), Error> {
		self.ask(&FromProcess::Settle { call, outcome }).await.map(drop)
	}
}
