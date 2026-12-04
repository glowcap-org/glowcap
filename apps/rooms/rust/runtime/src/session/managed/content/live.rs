//! A process hosts live objects through one reference. Any access that may
//! say a line may ask for it, and one process hosts under an access. The
//! reference admits each call under that access again, so its pause or
//! revocation stops the process's requests. Nothing a process sends is kept
//! past the session's process, so hosting is no receipt effect and its
//! verbs are read methods, as the typing verb is.
//!
//! A view follows the object a line links through a reference of its own.
//! Any access that may observe the workspace may ask for one, since what a
//! line links is part of what the line shows. The session reaches the
//! link's host for it, and keeps every reference the object's state holds.
//! Calling a control acts for the session's person, so only an access that
//! may interact is answered a reference that takes a call.
use super::{
	super::{following, live::PERMISSION},
	State, refuse,
};
use glowcap::{
	Argument, Result,
	loam::{Call, Invocation, ReadInterface, ReadMethod, Requirement},
};
use rooms_application::content::permissions::Permission;
use rooms_glowcap::{
	client::{Deadline, Tasks},
	live::{self as wire, FromProcess, FromView},
};
use std::rc::Rc;

pub(super) fn requirement(input: Invocation<'_>) -> Result<Requirement> {
	let allowed = match input.verb {
		// The asking turn reads what the view named, and says what is wrong
		// with it.
		wire::FOLLOWING => Permission::ObserveWorkspace,
		wire::CALLING => Permission::InteractWorkspace,
		_ if input.args.is_empty() => PERMISSION,
		_ => return Err(refuse("live-hosting takes nothing")),
	};
	Requirement::new(&[allowed.key()], &[])
}
/// Answer a view the follow it asked for. Each read and each call is
/// admitted under the view's access again, so a paused or revoked access
/// begins neither, and a follow that is not read is let go. The reference
/// takes a call only when the view asked `CALLING`.
pub(super) fn follow<P: Tasks + Deadline + Clone + 'static>(
	owner: &Rc<State<P>>,
	call: &mut Call<'_>,
	input: Invocation<'_>,
) -> Result<Argument> {
	let (wanted, parent) = wire::read_wanted(input.args).map_err(|invalid| refuse(&invalid.to_string()))?;
	let verbs = match input.verb {
		wire::CALLING => FromView::CALLS,
		_ => FromView::READS,
	};
	let methods: Vec<_> = verbs.iter().map(|verb| ReadMethod { verb, results: &[] }).collect();
	following::asked::open(owner, wanted, parent, |actor| {
		call.disclose_reads_copying(actor, &[ReadInterface { methods: &methods }], 0)
			.map(Argument::Reference)
	})
}
/// Answer the access that asks a view of its desk. The shared read scope
/// copies one method declaration for each verb a process says. Its existing
/// continuation count and byte budget own this cost and bound each call.
pub(super) fn invoke<P: Tasks + Deadline + Clone + 'static>(
	owner: &Rc<State<P>>,
	call: &mut Call<'_>,
) -> Result<Argument> {
	let hosting = owner.live.borrow().clone();
	let hosting = hosting.ok_or_else(|| refuse("session live hosting is not initialized"))?;
	let desk = hosting.desk(call.source()?).map_err(|why| refuse(&why.to_string()))?;
	let methods = FromProcess::VERBS.map(|verb| ReadMethod { verb, results: &[] });
	call.disclose_reads_copying(&desk, &[ReadInterface { methods: &methods }], 0)
		.map(Argument::Reference)
}
