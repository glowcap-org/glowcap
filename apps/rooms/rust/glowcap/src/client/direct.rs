//! Direct capability calls and the shared inbox receiver over actual turn context.
pub mod continuation;
pub mod publisher;
pub mod received_line;
use super::posted_line::PostedLine;
use super::*;
use crate::Value;
use rooms_application::{direct as policy, room::carries::Carried};

/// The receiver chooses which sibling verbs it supports and returns their real
/// outcome. Deferred durable work must use the Host resolver, not an early ack.
pub fn receiver<F>(mut receive: F) -> impl FnMut(Option<&str>, &[Argument]) -> Result<Argument, String>
where
	F: for<'a> FnMut(policy::Notice<'a, Ref>, Session) -> Result<Argument, String> + 'static,
{
	move |verb, args| {
		let verb = verb.ok_or("direct invocation is not supported")?;
		// One bounded stack view, no second decoded argument vector. Only dm
		// tolerates an excess suffix; every fixed-shape method still refuses it.
		let mut fields = [Value(&Argument::Void); policy::MAX_ARGUMENTS];
		for (field, arg) in fields.iter_mut().zip(args) {
			*field = Value(arg);
		}
		let notice = policy::read(verb, &fields[..args.len().min(policy::MAX_ARGUMENTS)]).map_err(|e| e.to_string())?;
		let session = glowcap::current_session()
			.map_err(|e| e.to_string())?
			.ok_or("a direct inbox needs a delivering session")?;
		receive(notice, session)
	}
}
/// What a direct line carries after its files. A direct peer states nothing
/// about what it carries, so the line holds each part its poster gave.
/// The slot after the text holds the route's reply capability, or `false` when
/// the route has none and the line has a tail.
fn tail(carried: &Carried, reply: Option<&Ref>) -> (Option<Argument>, Vec<Argument>) {
	let mut tail = Vec::new();
	rooms_application::room::tail::direct(&mut crate::Arguments, carried, &mut tail);
	let reply = reply.map(|reply| reply.clone().into());
	let slot = rooms_application::room::tail::reply_slot(reply, &tail, Argument::Boolean(false));
	(slot, tail)
}
pub struct Direct<D> {
	client: Client<D>,
	target: Option<Ref>,
	reply: Option<Ref>,
	registration: rooms_application::directory::registration::Id,
}
impl<D: Deadline> Direct<D> {
	/// Adopt an actual reply occurrence on its delivering connection.
	pub fn adopt(client: Client<D>, target: Ref, registration: rooms_application::directory::registration::Id) -> Self {
		Self {
			client,
			target: Some(target),
			reply: None,
			registration,
		}
	}
	fn adopt_owned(
		client: Client<D>,
		target: Ref,
		registration: rooms_application::directory::registration::Id,
	) -> Self {
		Self {
			client,
			target: Some(target),
			reply: None,
			registration,
		}
	}
	pub fn registration(&self) -> &rooms_application::directory::registration::Id {
		&self.registration
	}
	pub fn session(&self) -> &Session {
		&self.client.session
	}
	pub fn live(&self) -> bool {
		self.target.as_ref().is_some_and(|target| !target.released()) && self.session().is_open()
	}
	/// Reference identity is Host-scoped. Connection identity must agree before
	/// comparing arriving wrappers. This does not consult names or public keys.
	pub fn uses_route(&self, session: &Session, target: &Ref) -> bool {
		self.session().same_session(session)
			&& self
				.target
				.as_ref()
				.is_some_and(|held| held == target && !held.released())
	}
	/// Host a complete reply protocol on this route's actual connection.
	pub fn with_behavior(mut self, behavior: glowcap::Behavior) -> Result<Self, Error> {
		self.target()?;
		self.reply = Some(self.client.session.spawn(behavior)?);
		Ok(self)
	}
	fn target(&self) -> Result<&Ref, Error> {
		self.target.as_ref().ok_or_else(|| policy::Error::Ended.into())
	}
	pub fn file(&self, attachment: rooms_application::room::attachment::Attachment<Ref>) -> super::files::File<D>
	where
		D: Clone,
	{
		super::files::File::new(self.client.clone(), attachment)
	}
	pub async fn say(&self, text: &str) -> Result<Option<PostedLine<D>>, Error>
	where
		D: Clone,
	{
		self.say_carrying(text, &Carried::default()).await
	}
	/// Say a line with the previews its poster chose and the links it
	/// carries.
	pub async fn say_carrying(&self, text: &str, carried: &Carried) -> Result<Option<PostedLine<D>>, Error>
	where
		D: Clone,
	{
		let pending = {
			let (slot, tail) = tail(carried, self.reply.as_ref());
			let mut args = vec![text.into()];
			args.extend(slot);
			args.extend(tail);
			self.client.call(
				self.target()?,
				policy::DM,
				&args,
				"the peer did not answer the direct message",
			)
		};
		Ok(PostedLine::from_reply(self.client.clone(), pending.await?))
	}
	pub fn typing(&self, on: bool) -> Result<(), Error> {
		self.client.session.tell(self.target()?, policy::TYPING, &[on.into()])?;
		Ok(())
	}
	/// Release this line's occurrences. The Runtime owns the shared exporter
	/// connection, which may also carry sibling lines, files and delegated edits.
	pub fn close(&mut self) {
		self.reply = None;
		self.target = None;
	}
}
impl<D: Deadline + Tasks + Clone + 'static> directory::Directory<D> {
	pub async fn direct(
		&self,
		peer: &str,
		expected: Option<&rooms_application::directory::registration::Id>,
	) -> Result<Direct<D>, Error> {
		let introduced = self.introduce(peer, expected).await?;
		let (target, registration, session) = introduced.into_parts();
		Ok(Direct::adopt_owned(
			Client::from_shared_session(session, self.client().deadline.clone()),
			target,
			registration,
		))
	}
}

impl<D: Deadline + Tasks + Clone + 'static> Direct<D> {
	pub async fn send_files(
		&self,
		text: &str,
		owner: &super::sources::Sources<D>,
		files: Vec<super::sources::Source>,
	) -> Result<Option<PostedLine<D>>, Error> {
		self.send_files_carrying(text, &Carried::default(), owner, files).await
	}
	pub async fn send_files_carrying(
		&self,
		text: &str,
		carried: &Carried,
		owner: &super::sources::Sources<D>,
		files: Vec<super::sources::Source>,
	) -> Result<Option<PostedLine<D>>, Error> {
		let (slot, tail) = tail(carried, self.reply.as_ref());
		let mut leading = vec![text.into()];
		leading.extend(slot);
		let reply = owner
			.send_appended(&self.client, self.target()?, policy::DM, leading, files, tail)
			.await?;
		Ok(PostedLine::from_reply(self.client.clone(), Reply(reply)))
	}
}
