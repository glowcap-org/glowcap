//! Recover through the grant that actually invoked the selected workspace.
use super::{
	Session,
	content::refuse,
	continuation::{BATCH_MS, Recovery},
	retained,
};
use glowcap::{
	Argument, Ref, Result,
	loam::{Call, Invocation, Requirement},
};
use rooms_application::content::{permissions::Permission, session::records::continuation::Route};
use rooms_glowcap::client::{Deadline, Tasks, workspace::Workspace};

pub(super) const GRANT: &str = "own-direct-continuation-grant";

pub(super) fn requirement(input: Invocation<'_>, root: &Ref) -> Result<Requirement> {
	retained::authorize(input, root)?;
	Requirement::new(&[Permission::InteractWorkspace.key()], &[])
}

pub(super) fn invoke(call: &mut Call<'_>, input: Invocation<'_>, root: &Ref) -> Result<Argument> {
	requirement(input, root)?;
	let mut path = [[0; 33]; 65];
	if call.accounting_path(&mut path)? == 0 {
		return Err(refuse("the direct continuation requires its posting grant"));
	}
	Ok(Argument::Bytes(path[0].to_vec()))
}

impl<P: Tasks + Deadline + Clone + 'static> Session<P> {
	/// The local embedding owns the input workspace. The application still
	/// derives the posting grant inside Loam from that exact admitted source.
	pub async fn recover_local_direct(
		&self,
		workspace: &Workspace<P>,
		route: Route,
		entropy: &mut dyn crate::entropy::Entropy,
	) -> core::result::Result<Vec<Recovery>, crate::Error> {
		let platform = &self.state.platform;
		let start = platform.monotonic_millis();
		let root = self.state.writer.root().map_err(crate::Error::from)?;
		let pending = self
			.state
			.writer
			.host
			.send(workspace.reference(), GRANT, &[root.into()]);
		let Some(reply) = platform.within(BATCH_MS, async { pending.await }).await else {
			return Ok(vec![Recovery::Deferred(crate::Error::uncertain(
				"direct continuation grant timed out",
			))]);
		};
		let reply = reply?;
		let Argument::Bytes(bytes) = reply else {
			return Err(crate::Error::invalid("invalid direct continuation grant"));
		};
		let grant = bytes
			.as_slice()
			.try_into()
			.map_err(|_| crate::Error::invalid("invalid direct continuation grant"))?;
		self.recover_direct_continuations(workspace, route, grant, entropy, start)
			.await
			.map_err(crate::Error::from)
	}
}
