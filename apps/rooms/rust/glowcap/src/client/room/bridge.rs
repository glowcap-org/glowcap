use super::*;
use rooms_application::bridge::{self, Form};

impl<D: Deadline + Tasks + Clone + 'static> Room<D> {
	/// Fetch the membership's current form. An absent form and a refused call
	/// are distinct outcomes. No cached declaration stands in for the bridge.
	pub async fn bridge_form(&self) -> Result<Option<Form>, Error> {
		let answer = self
			.inner
			.client
			.call(
				&self.seat()?,
				bridge::ASK,
				&[],
				"the room did not answer its bridge form",
			)
			.await?;
		Ok(bridge::read_form(&Value(&answer.0))?)
	}
}
