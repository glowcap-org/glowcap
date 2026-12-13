//! Recover through the grant that actually invoked the selected workspace.
use super::{
	Session,
	content::refuse,
	continuation::{self, BATCH_MS, Recovery},
	records, retained,
};
use glowcap::{
	Argument, Ref, Result,
	loam::{Call, Invocation, Requirement},
};
use rooms_application::content::{
	permissions::Permission,
	session::{
		custody::{Coordinate, Role},
		records::continuation::Route,
	},
};
use rooms_glowcap::client::{Deadline, Tasks, direct::continuation::read_route, workspace::Workspace};

pub(super) const GRANT: &str = "own-direct-continuation-grant";

pub(super) fn requirement(input: Invocation<'_>, root: &Ref) -> Result<Requirement> {
	retained::authorize(input, root)?;
	if input.args.len() != 1 && read_route(&input.args[1..]).is_none() {
		return Err(refuse("invalid direct recovery route"));
	}
	Requirement::new(&[Permission::InteractWorkspace.key()], &[])
}

pub(super) fn invoke(call: &mut Call<'_>, input: Invocation<'_>, root: &Ref) -> Result<Argument> {
	requirement(input, root)?;
	if let Some(route) = read_route(&input.args[1..]) {
		continuation::installed(&records::metadata(input)?.intent, route)?;
	}
	Ok(Argument::Bytes(posting_grant(call)?.to_vec()))
}

pub(super) fn posting_grant(call: &Call<'_>) -> Result<[u8; 33]> {
	let mut path = [[0; 33]; 65];
	if call.accounting_path(&mut path)? == 0 {
		return Err(refuse("the direct continuation requires its posting grant"));
	}
	Ok(path[0])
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
		let Some(grant) = platform
			.within(BATCH_MS, self.direct_recovery_grant(workspace, None))
			.await
		else {
			return Ok(vec![Recovery::Deferred(crate::Error::uncertain(
				"direct continuation grant timed out",
			))]);
		};
		let grant = grant?;
		self.recover_direct_continuations(workspace, route, grant, entropy, start)
			.await
			.map_err(crate::Error::from)
	}

	/// Recheck the original source and, for an attached requester, its installed route.
	pub(super) async fn direct_recovery_grant(
		&self,
		workspace: &Workspace<P>,
		route: Option<Route>,
	) -> Result<[u8; 33]> {
		let mut args = vec![self.state.writer.root()?.into()];
		if let Some(route) = route {
			for coordinate in [
				Coordinate::new(Role::DirectAccess, route.access),
				Coordinate::new(Role::DirectInbox, route.inbox),
			] {
				let encoded =
					serde_json::to_string(&coordinate).map_err(|_| refuse("invalid direct recovery route"))?;
				args.push(encoded.into());
			}
		}
		let reply = self.state.writer.host.send(workspace.reference(), GRANT, &args).await?;
		let Argument::Bytes(bytes) = reply else {
			return Err(refuse("invalid direct continuation grant"));
		};
		bytes
			.as_slice()
			.try_into()
			.map_err(|_| refuse("invalid direct continuation grant"))
	}
}
