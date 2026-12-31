//! Charge forwarded workspace operations to their initiating access.
use super::*;

impl<P: Tasks + Deadline + Clone + 'static> loam::ForwardAdmission for SessionContent<P> {
	fn admit_forward(&self, call: &mut Call<'_>, input: loam::ForwardWork<'_>) -> Result<()> {
		let owner = self.owner(input.selector)?;
		if super::super::admission::admitted_effect(input.selector) {
			return Ok(());
		}
		use rooms_application::{admission::Class, protocol_data as wire};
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
			| "withdraw"
			| "discard"
			| "revoke"
			| rooms_application::signaling::DONE
			| rooms_application::signaling::DECLINE
			| "close"
			| "removeLease"
			| "closeConnection"
			| continuation::RETIRE => Class::Cleanup,
			verb if rooms_application::room::post::posts(verb) => Class::Message,
			wire::EDIT | wire::DM | wire::REFILE | wire::SET_SUBJECT => Class::Message,
			wire::TYPING | wire::AWAY | wire::SET_PROFILE | rooms_application::room::threads::PUBLISH => {
				Class::Transient
			}
			"subscribe" => Class::Join,
			"ready" => Class::Recipient,
			wire::WRITE => Class::Transfer,
			wire::ATTACH | rooms_application::room::receipt::ATTACH => Class::Upload,
			"offerRoom"
			| continuation::OFFER
			| continuation::REDEEM
			| continuation::VERIFY
			| "handRoom"
			| "offerArchive"
			| "handArchive"
			| "addLease"
			| rooms_application::room::invitation::MINT
			| rooms_application::bridge::SUBMIT => Class::Create,
			"read" if matches!(input.selector, "activity-file" | "file-reader") => Class::Transfer,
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
