//! A process hosts live objects through one reference. Any access that may
//! say a line may ask for it, and one process hosts under an access. The
//! reference admits each call under that access again, so its pause or
//! revocation stops the process's requests. Nothing a process sends is kept
//! past the session's process, so hosting is no receipt effect and its
//! verbs are read methods, as the typing verb is.
//!
use super::{super::live::PERMISSION, State, refuse};
use glowcap::{
	Argument, Result,
	loam::{Call, Invocation, ReadInterface, ReadMethod, Requirement},
};
use rooms_glowcap::{
	client::{Deadline, Tasks},
	live::FromProcess,
};
use std::rc::Rc;

pub(super) fn requirement(input: Invocation<'_>) -> Result<Requirement> {
	if !input.args.is_empty() {
		return Err(refuse("live-hosting takes nothing"));
	}
	Requirement::new(&[PERMISSION.key()], &[])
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
