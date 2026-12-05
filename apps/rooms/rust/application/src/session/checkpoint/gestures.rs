//! Room gestures become command material from the authoritative checkpoint.
//! The directory identity captured here is checked again before every retry.
use super::{Checkpoint, fields::*, model::*};
use crate::room::policy::RoomPolicy;
use alloc::{
	string::{String, ToString},
	vec::Vec,
};
use serde::Serialize;
mod direct;
mod sharing;
pub use direct::{DirectGesture, Invalid as DirectInvalid};
pub use sharing::ShareRoom;

pub struct RoomGesture {
	name: &'static str,
	arguments: Vec<String>,
	directory: Id,
	expected: Option<(Id, Field, crate::directory::registration::NicknameAllocation)>,
}
fn expected(directory: &Directory) -> (Id, Field, crate::directory::registration::NicknameAllocation) {
	(
		directory.locator.clone(),
		directory.nick.clone(),
		directory.nick_allocation,
	)
}
impl RoomGesture {
	pub fn retained_bytes(&self) -> usize {
		use crate::fields::footprint::HeapBytes;
		core::mem::size_of::<Self>()
			+ self.directory.heap_bytes()
			+ self.arguments.capacity() * core::mem::size_of::<String>()
			+ self.arguments.iter().map(String::capacity).sum::<usize>()
			+ self
				.expected
				.as_ref()
				.map_or(0, |(locator, nick, _)| locator.heap_bytes() + nick.heap_bytes())
	}
	pub fn name(&self) -> &'static str {
		self.name
	}
	pub fn arguments(&self) -> &[String] {
		&self.arguments
	}
	pub fn check(&self, checkpoint: &Checkpoint) -> Result<(), &'static str> {
		let actual = checkpoint
			.0
			.directories
			.0
			.iter()
			.find(|directory| directory.id == self.directory);
		let stable = match (actual, &self.expected) {
			(None, None) => true,
			(Some(actual), Some(expected)) => {
				actual.locator == expected.0 && actual.nick == expected.1 && actual.nick_allocation == expected.2
			}
			_ => false,
		};
		if stable {
			Ok(())
		} else {
			Err("The room's directory or nickname changed; repeat the action from the current view")
		}
	}
}
pub struct Destination<'a> {
	pub directory: &'a str,
	pub locator: &'a str,
	pub name: &'a str,
	pub nick: &'a str,
	pub nick_allocation: crate::directory::registration::NicknameAllocation,
	pub link: Option<&'a str>,
	pub policy: RoomPolicy,
}
fn encode(value: &impl Serialize) -> Result<String, &'static str> {
	serde_json::to_string(value).map_err(|_| "Could not encode the Rooms gesture")
}
impl Checkpoint {
	fn gesture_directory(&self, id: &str) -> Result<&Directory, &'static str> {
		self.0
			.directories
			.0
			.iter()
			.find(|directory| directory.id.text().as_str() == Some(id))
			.ok_or("The room's directory is no longer in this session")
	}
}
