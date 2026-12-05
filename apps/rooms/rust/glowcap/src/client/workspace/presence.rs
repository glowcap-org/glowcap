//! A typing sender holds a source-mediated facet for one exact conversation.
use super::*;

pub struct ThreadPublisher<D> {
	caller: Caller<D>,
	reference: Ref,
}

pub struct Typing<D> {
	caller: Caller<D>,
	reference: Ref,
}
impl<D: Deadline + Clone> Workspace<D> {
	/// The current snapshot supplies the selected seat/route coordinate. This
	/// sender never follows a replacement row or substitutes another grant.
	pub async fn typing_sender(&self, conversation: &str, target: custody::Coordinate) -> Result<Typing<D>, Error> {
		if !rooms_application::fields::Text::<1024, true>::accepts_utf16(conversation.encode_utf16())
			|| !matches!(target.role, custody::Role::RoomSeat | custody::Role::DirectAccess)
		{
			return Err(loam::refusal("invalid typing conversation or target").into());
		}
		let reference = self.selected_sender("typing-sender", conversation, target).await?;
		Ok(Typing {
			caller: self.caller.clone(),
			reference,
		})
	}

	/// Open a publisher checked against this access, the selected room seat,
	/// and the source that installed it. A replaced seat cannot be reused.
	pub async fn thread_publisher(
		&self,
		conversation: &str,
		target: custody::Coordinate,
	) -> Result<ThreadPublisher<D>, Error> {
		let reference = self.selected_sender("thread-publisher", conversation, target).await?;
		Ok(ThreadPublisher {
			caller: self.caller.clone(),
			reference,
		})
	}

	async fn selected_sender(
		&self,
		verb: &'static str,
		conversation: &str,
		target: custody::Coordinate,
	) -> Result<Ref, Error> {
		let snapshot = self.snapshot().await?;
		let source = snapshot
			.intent
			.conversations
			.as_slice()
			.iter()
			.find(|row| row.id().text().as_str() == Some(conversation))
			.and_then(|row| match row {
				workspace::Conversation::Room(row) => row.source,
				workspace::Conversation::Direct(row) => row.source,
			})
			.ok_or_else(|| loam::refusal("typing conversation has no initiating source"))?;
		let source = custody::Coordinate {
			role: custody::Role::SessionAccess,
			key: source.retag(),
		};
		self.reader(
			verb,
			&[
				conversation.into(),
				coordinate_text(target)?.into(),
				coordinate_text(source)?.into(),
			],
		)
		.await
	}
}
impl<D: Deadline> Typing<D> {
	pub async fn set(&self, on: bool) -> Result<(), Error> {
		let reply = self
			.caller
			.call(
				&self.reference,
				rooms_application::protocol_data::TYPING,
				&[on.into()],
				"the typing target did not answer",
			)
			.await?;
		if reply != Argument::Void {
			return Err(loam::refusal("invalid typing acknowledgment").into());
		}
		Ok(())
	}
}

impl<D: Deadline> ThreadPublisher<D> {
	/// Publish or withdraw this thread's standalone link without exposing the
	/// room membership's other methods.
	pub async fn set(
		&self,
		key: &rooms_application::room::threads::PublicationKey,
		link: Option<&rooms_application::room::links::LineLink>,
	) -> Result<(), Error> {
		use rooms_application::room::threads::{PUBLISH, WITHDRAW};
		let mut args = vec![key.encode().into()];
		let verb = if let Some(link) = link {
			args.extend([link.kind().as_str().into(), link.link().into()]);
			PUBLISH
		} else {
			WITHDRAW
		};
		let reply = self
			.caller
			.call(
				&self.reference,
				verb,
				&args,
				"the room did not answer the thread publication",
			)
			.await?;
		if reply != Argument::Void {
			return Err(loam::refusal("invalid thread publication acknowledgment").into());
		}
		Ok(())
	}
}
