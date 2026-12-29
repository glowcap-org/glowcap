//! Where one admitted recording is stored.
use super::*;
use rooms_glowcap::client::archive::Archive;

pub(super) enum Writer<P: Platform> {
	/// This session's own archive.
	Device,
	/// An archive held elsewhere. The writer outlives capture and both storage
	/// writes, so neither can go to a different archive.
	Held(Archive<P>),
}
impl<B: Backend, P: Platform> Worker<B, P> {
	pub(super) async fn writer(&self, destination: Destination) -> Result<Writer<P>, Error> {
		let reference = match destination {
			Destination::Device => return Ok(Writer::Device),
			Destination::Held(reference) => reference,
			Destination::Restoring(target) => target.reference().await?,
		};
		Ok(Writer::Held(Archive::local(
			self.runtime.host().clone(),
			self.state.platform.clone(),
			reference,
		)))
	}
}
