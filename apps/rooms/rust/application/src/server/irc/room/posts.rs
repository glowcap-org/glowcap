//! Posts on their way to IRC. A post is admitted, delivered by the adapter,
//! then committed or abandoned. A post that names its operation keeps that
//! name for a while, so a member whose answer was lost can ask again without
//! speaking to the channel twice.
use super::*;
use crate::room::{ArgumentView, correlation, place::Place, post};
use alloc::collections::BTreeSet;

/// How many named posts the room remembers for each poster: as many as one
/// session waits on at once. One more pushes out the poster's oldest name the
/// channel heard, or their oldest when it heard none. A post under a name that
/// left is a new line.
const MAX_NAMED: usize = crate::content::session::custody::MAX_EFFECTS;

/// Each poster's latest named posts, under their folded nick.
pub(super) type Names = BTreeMap<String, VecDeque<Named>>;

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
	pub line: LineId,
	connection: C,
	operation: Option<String>,
}

/// One named post, and whether the channel has heard it.
#[derive(Debug)]
pub(super) struct Named {
	operation: String,
	text: String,
	line: LineId,
	heard: bool,
}

impl<C: Copy + Ord, R: Clone> Room<C, R> {
	/// What a post its poster already named is answered with: the line again,
	/// or a refusal when IRC may have it or the words differ. None is a new
	/// post. A name is the poster's own random word, so it finds its line
	/// across a reconnect.
	pub fn repeated(&mut self, connection: C, asked: Asked<'_>) -> Result<Option<Effects<C, R>>, Refusal> {
		let from = String::from(self.speaker(connection)?);
		let Some(named) = asked.operation.and_then(|operation| {
			let posts = self.named.get(&fold(&from))?;
			posts.iter().find(|named| named.operation == operation)
		}) else {
			return Ok(None);
		};
		if named.text != asked.text {
			return Err(Refusal::plain("this message was already sent with other words"));
		}
		if !named.heard {
			return Err(Refusal::coded(
				FailureCode::DeliveryUncertain,
				"this message may already have reached IRC",
			));
		}
		let again = Notice::Line {
			from,
			text: named.text.clone(),
			line: named.line,
			operation: Some(named.operation.clone()),
		};
		let mut effects = Effects::said();
		self.tell_one(&mut effects, connection, again);
		Ok(Some(effects))
	}
	/// Admit one new post without changing either side. A caller asks
	/// `repeated` first.
	pub fn prepare_post(&mut self, connection: C, asked: Asked<'_>) -> Result<Post<C>, Refusal> {
		let from = String::from(self.speaker(connection)?);
		if asked.text.contains(['\r', '\n']) {
			return Err(Refusal::plain(
				"IRC sends one line at a time. Remove the line breaks and send it again",
			));
		}
		let most = self.line_bytes();
		if asked.text.len() as u64 > most {
			return Err(Refusal::plain(format!(
				"a bridged IRC line may be at most {most} bytes"
			)));
		}
		let line = self.reserve_line()?;
		if let Some(operation) = asked.operation {
			let posts = self.names_of(&from);
			if posts.len() == MAX_NAMED {
				let settled = posts.iter().position(|named| named.heard);
				posts.remove(settled.unwrap_or(0));
			}
			posts.push_back(Named {
				operation: operation.into(),
				text: asked.text.into(),
				line,
				heard: false,
			});
		}
		Ok(Post {
			from,
			text: asked.text.into(),
			line,
			connection,
			operation: asked.operation.map(String::from),
		})
	}
	/// The names one seated poster holds. Names outlast their poster's seat, so
	/// a reconnect finds them, until as many posters hold some as the room
	/// seats. Then those of the ones who left go.
	fn names_of(&mut self, poster: &str) -> &mut VecDeque<Named> {
		let poster = fold(poster);
		if self.named.len() >= VIEWER_LIMIT && !self.named.contains_key(&poster) {
			let seated: BTreeSet<_> = self
				.members
				.values()
				.filter_map(|member| member.nick.as_deref())
				.map(fold)
				.collect();
			self.named.retain(|poster, _| seated.contains(poster));
		}
		self.named.entry(poster).or_default()
	}
	/// Echo a post already accepted by its IRC delivery. Its poster hears the
	/// operation it answers, and everybody else hears the line alone.
	pub fn commit_post(&mut self, post: &Post<C>) -> Effects<C, R> {
		if let Some(posts) = self.named.get_mut(&fold(&post.from))
			&& let Some(named) = posts.iter_mut().find(|named| named.line == post.line)
		{
			named.heard = true;
		}
		let mut effects = Effects::said();
		for (connection, member) in &self.members {
			let line = Notice::Line {
				from: post.from.clone(),
				text: post.text.clone(),
				line: post.line,
				operation: (*connection == post.connection)
					.then(|| post.operation.clone())
					.flatten(),
			};
			effects.tells.push((*connection, member.inbox.clone(), line));
		}
		effects
	}
	/// Let go of the name of a post IRC never got, so its poster may send it
	/// again. A post that may have got there keeps its name, and is refused.
	pub fn abandon_post(&mut self, line: LineId) {
		self.named.retain(|_, posts| {
			posts.retain(|named| named.line != line);
			!posts.is_empty()
		});
	}
}
