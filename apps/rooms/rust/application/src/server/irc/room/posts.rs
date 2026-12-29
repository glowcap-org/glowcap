//! Posts on their way to IRC. A post is admitted, delivered by the adapter,
//! then committed or abandoned. A post that names its operation keeps that
//! name for a while, so a member whose answer was lost can ask again without
//! speaking to the channel twice.
use super::*;
use crate::room::{ArgumentView, correlation, place::Place, post};

/// How many named posts a room remembers. The oldest name leaves first, and
/// a post under a name that left is a new line.
const MAX_NAMED: usize = 64;

/// What one post asks for: its text, and the operation it answers when the
/// poster named one. IRC keeps no previews and no links, so a line is taken
/// without them, as a room that does not carry them says it will.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Asked<'a> {
	pub text: &'a str,
	pub operation: Option<&'a str>,
}
impl<'a> Asked<'a> {
	/// The shape `verb` posts a line in here, or none when it is no post a
	/// bridged room answers.
	pub fn shape(verb: &str) -> Option<post::Shape> {
		post::LINE
			.shape(verb)
			.filter(|shape| matches!(shape, post::Shape::Plain | post::Shape::Correlated))
	}
	pub fn read<A: ArgumentView>(shape: post::Shape, args: &'a [A]) -> Result<Self, Refusal> {
		let text = args
			.first()
			.and_then(ArgumentView::text)
			.ok_or_else(|| Refusal::plain("an IRC bridge post needs one text line"))?;
		let carried = post::read(shape, text, args[1..].iter()).map_err(|error| Refusal::plain(error.to_string()))?;
		if carried.place != Place::Main || carried.act.is_some() {
			return Err(Refusal::plain("this room does not carry threads"));
		}
		let operation = match shape.named(args) {
			None => None,
			Some(named) => Some(
				named
					.text()
					.filter(|operation| correlation::valid(operation))
					.ok_or_else(|| Refusal::plain("post needs its bounded operation identity"))?,
			),
		};
		Ok(Self { text, operation })
	}
}

/// A post admitted but not yet delivered to IRC: the gateway delivers it
/// as the member, then commits the same authorship to Rooms.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Post<C> {
	pub from: String,
	pub text: String,
	connection: C,
	line: LineId,
	operation: Option<String>,
}

/// What a post meets when it is admitted.
#[derive(Debug)]
pub enum Admitted<C, R> {
	/// A new line for the adapter to deliver, then commit or abandon.
	New(Post<C>),
	/// The channel already heard this one. Its poster is told again.
	Heard(Effects<C, R>),
}

/// One named post, and whether the channel has heard it.
#[derive(Debug)]
pub(super) struct Named {
	operation: String,
	from: String,
	text: String,
	line: LineId,
	heard: bool,
}

impl<C: Copy + Ord, R: Clone> Room<C, R> {
	/// Admit one post without changing either side. A name is the poster's
	/// own random word, so it finds its line across a reconnect.
	pub fn prepare_post(&mut self, connection: C, asked: Asked<'_>) -> Result<Admitted<C, R>, Refusal> {
		let from = self.speaker(connection)?.nick.clone();
		let Asked { text, operation } = asked;
		if let Some(named) =
			operation.and_then(|operation| self.named.iter().find(|named| named.operation == operation))
		{
			if named.text != text {
				return Err(Refusal::plain("this message was already sent with other words"));
			}
			if !named.heard {
				return Err(Refusal::plain("this message may already have reached IRC"));
			}
			let mut effects = Effects::said();
			let again = Notice::Line {
				from: named.from.clone(),
				text: named.text.clone(),
				line: named.line,
				operation: Some(named.operation.clone()),
			};
			self.tell_one(&mut effects, connection, again);
			return Ok(Admitted::Heard(effects));
		}
		let line = self.reserve_line()?;
		if let Some(operation) = operation {
			if self.named.len() == MAX_NAMED {
				self.named.pop_front();
			}
			self.named.push_back(Named {
				operation: operation.into(),
				from: from.clone(),
				text: text.into(),
				line,
				heard: false,
			});
		}
		Ok(Admitted::New(Post {
			from,
			text: text.into(),
			connection,
			line,
			operation: operation.map(String::from),
		}))
	}
	/// Echo a post already accepted by its IRC delivery. Its poster hears the
	/// operation it answers, and everybody else hears the line alone.
	pub fn commit_post(&mut self, post: &Post<C>) -> Effects<C, R> {
		if let Some(named) = self.named.iter_mut().find(|named| named.line == post.line) {
			named.heard = true;
		}
		let mut effects = Effects::said();
		for (connection, member) in &self.members {
			let operation = post.operation.clone().filter(|_| *connection == post.connection);
			let line = Notice::Line {
				from: post.from.clone(),
				text: post.text.clone(),
				line: post.line,
				operation,
			};
			effects.tells.push((*connection, member.inbox.clone(), line));
		}
		effects
	}
	/// Let go of the name of a post IRC never got, so its poster may send it
	/// again. A post that may have got there keeps its name, and is refused.
	pub fn abandon_post(&mut self, post: &Post<C>) {
		self.named.retain(|named| named.line != post.line);
	}
}
