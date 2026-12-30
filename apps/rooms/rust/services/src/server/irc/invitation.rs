//! IRC room invitations reuse the host room's portable claim/admission state.
use super::*;
use glowcap::{Argument, current_session};
use rooms_application::{
	failure::FailureCode,
	room::{invitation::CLAIM, policy::MembershipKind},
	server::{invitation::Admission, rooms::MAX_ROOM_INVITATIONS},
};

/// One invitation the bridge holds. Its references only borrow it, so taking
/// it out of the bridge ends them all.
pub(super) struct Invitation {
	pub(super) minter: u64,
	admission: Rc<RefCell<Admission>>,
}

pub(super) fn ended() -> String {
	FailureCode::InvitationEnded.line("this room invitation has ended")
}

pub(super) fn mint(
	shared: &Shared,
	publication: &Rc<Publication>,
	minter: u64,
	args: &[Argument],
) -> Result<Argument, String> {
	members::speaks(&shared.borrow(), publication, minter)?;
	let kind = match args {
		[Argument::String(kind)] => MembershipKind::parse(kind),
		_ => None,
	}
	.ok_or("mintInvitation takes one observer or participant membership kind")?;
	{
		// The person a spent invitation let in keeps their seat without it.
		let mut held = publication.invitations.borrow_mut();
		held.retain(|invitation| !invitation.admission.borrow().is_spent());
		if held.len() >= MAX_ROOM_INVITATIONS {
			return Err(format!(
				"this IRC bridge already holds {MAX_ROOM_INVITATIONS} unused invitations"
			));
		}
	}
	let session = current_session()
		.map_err(|e| e.to_string())?
		.ok_or("an invitation needs a calling session")?;
	let admission = Rc::new(RefCell::new(Admission::default()));
	let (shared, held, claim) = (shared.clone(), publication.clone(), Rc::downgrade(&admission));
	let capability = session
		.spawn(move |verb, args| {
			if !held.active.get() || shared.borrow().irc.stopping {
				return Err(retired());
			}
			if verb != Some(CLAIM) {
				return Err(format!("a room invitation has no method {verb:?}"));
			}
			let [Argument::String(receipt)] = args else {
				return Err("claimInvitation takes one 128-bit lowercase hexadecimal receipt".into());
			};
			let session = current_session()
				.map_err(|e| e.to_string())?
				.ok_or("an invitation claim needs a calling session")?;
			{
				let mut state = shared.borrow_mut();
				let (caller, _) = super::super::rooms::caller(&mut state)?;
				state.ingress(caller)?;
				state.admit_work(caller, rooms_application::admission::Class::Read, 1)?;
			}
			claim.upgrade().ok_or_else(ended)?.borrow_mut().claim(receipt)?;
			session
				.spawn(rooms::gated_entrance(
					shared.clone(),
					held.clone(),
					kind,
					Some(claim.clone()),
				))
				.map(Argument::Reference)
				.map_err(|e| e.to_string())
		})
		.map_err(|e| e.to_string())?;
	publication
		.invitations
		.borrow_mut()
		.push(Invitation { minter, admission });
	Ok(Argument::Reference(capability))
}
