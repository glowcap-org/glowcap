//! The names of a bot's operations, for the notes and claims a test writes by
//! hand.
use super::rig::Rig;
use hmac::{Hmac, KeyInit, Mac};
use rooms_application::{
	archive::identity::{FILE, Identity},
	fields::lower_hex,
};
use sha2::Sha256;

/// An operation in the form the bot names one, which no bot issued.
pub fn operation(index: usize) -> String {
	format!("{index:032x}-{index:064x}")
}

/// An operation the bot of `rig` issued, once it has served and kept its key.
pub fn bot_operation(rig: &Rig, index: usize) -> String {
	let identity = Identity::decode(&std::fs::read(rig.dir.join(FILE)).unwrap()).unwrap();
	let nonce = format!("{index:032x}");
	let mut mac = Hmac::<Sha256>::new_from_slice(identity.entropy()).unwrap();
	mac.update(b"glowcap Rooms bot action v1\0");
	mac.update(nonce.as_bytes());
	format!("{nonce}-{}", lower_hex(&mac.finalize().into_bytes()))
}
