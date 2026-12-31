//! Charge forwarded workspace operations to their initiating access.
use super::*;

impl<P: Tasks + Deadline + Clone + 'static> loam::ForwardAdmission for SessionContent<P> {
	fn admit_forward(&self, call: &mut Call<'_>, input: loam::ForwardWork<'_>) -> Result<()> {
		let owner = self.owner(input.selector)?;
		if super::super::admission::admitted_effect(input.selector) {
			return Ok(());
		}
		use rooms_application::{admission::Class, direct, protocol_data as wire, server::irc::gateway};
		use rooms_glowcap::client::direct::continuation;
		if input.selector == continuation::SENDER {
			let valid = match input.method {
				continuation::OFFER => input.material_bytes <= continuation::OFFER_MATERIAL_BYTES,
				continuation::RETIRE => input.material_bytes == continuation::RETIRE_MATERIAL_BYTES,
				_ => false,
			};
			if !valid {
				return Err(refuse("direct continuation update exceeds its wire budget"));
			}
		}
		if input.selector == continuation::REDEEMER && input.material_bytes > continuation::REDEMPTION_MATERIAL_BYTES {
			return Err(refuse("direct continuation operation exceeds its wire budget"));
		}
		let class = match input.method {
			wire::LEAVE
			| wire::STEP_OUT
			| wire::WITHDRAW
			| wire::DISCARD
			| wire::REVOKE
			| rooms_application::signaling::DONE
			| rooms_application::signaling::DECLINE
			| "close"
			| gateway::REMOVE_LEASE
			| gateway::CLOSE_CONNECTION
			| continuation::RETIRE => Class::Cleanup,
			verb if rooms_application::room::post::posts(verb) => Class::Message,
			wire::EDIT | wire::DM | wire::REFILE | wire::SET_SUBJECT => Class::Message,
			wire::TYPING | wire::AWAY | wire::SET_PROFILE | rooms_application::room::threads::PUBLISH => {
				Class::Transient
			}
			wire::SUBSCRIBE => Class::Join,
			"ready" => Class::Recipient,
			wire::WRITE => Class::Transfer,
			wire::ATTACH | rooms_application::room::receipt::ATTACH => Class::Upload,
			direct::OFFER_ROOM
			| continuation::OFFER
			| continuation::REDEEM
			| continuation::VERIFY
			| direct::HAND_ROOM
			| direct::OFFER_ARCHIVE
			| direct::HAND_ARCHIVE
			| gateway::ADD_LEASE
			| rooms_application::room::invitation::MINT
			| rooms_application::bridge::SUBMIT => Class::Create,
			wire::READ if matches!(input.selector, "activity-file" | "file-reader") => Class::Transfer,
			_ if input.selector == "signaling-route" => Class::Signal,
			_ => Class::Read,
		};
		owner
			.admission
			.borrow_mut()
			.work(
				call,
				class,
				(class == Class::Message).then_some(input.material_bytes),
				owner.platform.monotonic_millis(),
			)
			.map_err(super::super::admission::callback_error)
	}
}
