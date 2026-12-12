//! What a session says with a process it hosts live objects for, with a
//! reader of one, and with a view of one it follows.
//!
//! A process asks the session's `HOSTING` verb for the reference it asks
//! everything else through, and first attaches there with its inbox, the
//! reference the session sends its calls to. A reader asks through a
//! share's link or a reference a send carried, and its sends go to the
//! inbox it follows with. A view asks the session's `FOLLOWING` verb for
//! the reference it reads one follow through, or its `CALLING` verb for one
//! that also calls the controls the object's copy names. Both ends read and
//! write the values here, so the two cannot differ.
use crate::{Arguments, Value};
use glowcap::{Argument, Ref};
use rooms_application::{
	files::FileArgument,
	live::{
		Controls, Depth, Detail, Held, Share, Snapshot,
		following::{ChildStamp, ControlStamp, Stopped, View, Wanted},
		hosting::{Call, CallId, ObjectId, ShareId},
	},
	room::BuildArguments,
	word::Word,
};

mod reading;
pub use reading::told;

/// The session verb a process asks to host. It answers the reference the
/// process asks everything else through.
pub const HOSTING: &str = "live-hosting";
/// The session verb a view asks to follow the object a line links. It
/// answers the reference the view reads that follow through.
pub const FOLLOWING: &str = "live-following";
/// The session verb a view asks to follow an object and call the controls
/// its copy names. It answers a reference that takes a call as well, and
/// only an access that may interact is answered one.
pub const CALLING: &str = "live-calling";
/// What a reader says to call a control, and what the session then sends
/// the inbox of the process that answers it.
pub const CALL: &str = "call";
/// What the session sends a reader's inbox: one page of a send.
pub const SEND: &str = "send";
/// What the session sends a reader's inbox when its follow has ended.
pub const ENDED: &str = "ended";
/// What goes with `ENDED`: why, in the line a refusal to follow is written
/// as.
pub fn ended(why: &str) -> [Argument; 1] {
	[Argument::String(why.into())]
}

const ATTACH: &str = "attach";
const OPEN: &str = "open";
const CHANGE: &str = "change";
const WITHDRAW: &str = "withdraw";
const LINK: &str = "link";
const SHARE: &str = "share";
pub const TAKE_LIFETIME: &str = "take-share-lifetime";
const SHARE_LIFETIME: &str = "share-lifetime";
const UNSHARE: &str = "unshare";
const REGISTER_DIRECT_CONTINUATION: &str = "register-direct-continuation";
const RETIRE_DIRECT_CONTINUATION: &str = "retire-direct-continuation";
/// How long the secret that names a share is.
pub const NAME_BYTES: usize = 32;
const SETTLE: &str = "settle";
const REFUSE: &str = "refuse";
const FOLLOW: &str = "follow";
const UNFOLLOW: &str = "unfollow";
const READ: &str = "read";
const RELEASE: &str = "release";

/// Why a request does not read.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Invalid {
	Verb,
	Arguments,
}
impl core::fmt::Display for Invalid {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::Verb => "a live object's host and its readers do not know this verb",
			Self::Arguments => "a live object's verb was not given the values it takes",
		})
	}
}
impl core::error::Error for Invalid {}
impl From<Invalid> for String {
	fn from(invalid: Invalid) -> Self {
		invalid.to_string()
	}
}

fn number(value: u64) -> Argument {
	Arguments::integer(value)
}
fn read_number(value: &Argument) -> Result<u64, Invalid> {
	Value(value).natural().ok_or(Invalid::Arguments)
}
fn read_held(value: &Argument) -> Result<Held, Invalid> {
	let held = u32::try_from(read_number(value)?);
	held.map(Held).map_err(|_| Invalid::Arguments)
}
fn read_word(value: &Argument) -> Result<Word, Invalid> {
	value.as_str().and_then(Word::new).ok_or(Invalid::Arguments)
}

/// What a process asks of the session that hosts for it.
#[derive(Clone, Debug, PartialEq)]
pub enum FromProcess<'a> {
	/// Host as the one that asks this, with each call of a control sent to
	/// `inbox`. A process says this before anything else, and again to
	/// change where its calls go.
	Attach {
		inbox: &'a Ref,
	},
	/// Open an object of a kind from a whole state, alone or under a number
	/// of an object this process opened. The answer is the object's number.
	Open {
		kind: &'a str,
		state: &'a [u8],
		under: Option<(ObjectId, Held)>,
	},
	Change {
		object: ObjectId,
		change: &'a [u8],
	},
	Withdraw {
		object: ObjectId,
	},
	/// Name `target` by a number of `object`, both opened by this process,
	/// without keeping it: each lasts as it would unlinked.
	Link {
		object: ObjectId,
		held: Held,
		target: ObjectId,
	},
	/// Share an object. The answer reads with `read_shared`. A share
	/// `named` by a secret keeps one link for it: a later share with the
	/// same name replaces it under that link.
	Share {
		object: ObjectId,
		shown: Share,
		named: Option<&'a [u8; NAME_BYTES]>,
	},
	/// Observe the lifetime of a standing publication of this share.
	ShareLifetime {
		share: ShareId,
		inbox: &'a Ref,
	},
	Unshare {
		share: ShareId,
	},
	RegisterDirectContinuation {
		object: ObjectId,
		turn: &'a [u8; 32],
	},
	RetireDirectContinuation {
		object: ObjectId,
		turn: &'a [u8; 32],
	},
	/// Answer a call with its outcome, or with the line that refuses it.
	Settle {
		call: CallId,
		outcome: Result<&'a [u8], &'a str>,
	},
}

impl<'a> FromProcess<'a> {
	/// Every verb a process says, for the session to admit.
	pub const VERBS: [&'static str; 12] = [
		ATTACH,
		OPEN,
		CHANGE,
		WITHDRAW,
		LINK,
		SHARE,
		SHARE_LIFETIME,
		UNSHARE,
		REGISTER_DIRECT_CONTINUATION,
		RETIRE_DIRECT_CONTINUATION,
		SETTLE,
		REFUSE,
	];

	/// The verb a process said, as this module names it.
	pub fn verb(said: Option<&str>) -> Result<&'static str, Invalid> {
		let known = Self::VERBS.into_iter().find(|verb| said == Some(*verb));
		known.ok_or(Invalid::Verb)
	}

	pub fn write(&self) -> (&'static str, Vec<Argument>) {
		let mut args = Vec::new();
		let verb = match self {
			Self::Attach { inbox } => {
				args.push(Argument::Reference((*inbox).clone()));
				ATTACH
			}
			Self::Open { kind, state, under } => {
				args.extend([Argument::String((*kind).into()), Argument::Bytes(state.to_vec())]);
				if let Some((parent, held)) = under {
					args.extend([number(parent.0), number(held.0.into())]);
				}
				OPEN
			}
			Self::Change { object, change } => {
				args.extend([number(object.0), Argument::Bytes(change.to_vec())]);
				CHANGE
			}
			Self::Withdraw { object } => {
				args.push(number(object.0));
				WITHDRAW
			}
			Self::Link { object, held, target } => {
				args.extend([number(object.0), number(held.0.into()), number(target.0)]);
				LINK
			}
			Self::Share { object, shown, named } => {
				args.push(number(object.0));
				args.extend(named.map(|secret| Argument::Bytes(secret.to_vec())));
				args.push(Argument::String(shown.detail.word().into()));
				let words = shown.controls.words().iter();
				args.extend(words.map(|word| Argument::String(word.as_str().into())));
				SHARE
			}
			Self::ShareLifetime { share, inbox } => {
				args.extend([number(share.0), Argument::Reference((*inbox).clone())]);
				SHARE_LIFETIME
			}
			Self::Unshare { share } => {
				args.push(number(share.0));
				UNSHARE
			}
			Self::RegisterDirectContinuation { object, turn } => {
				args.extend([number(object.0), Argument::Bytes(turn.to_vec())]);
				REGISTER_DIRECT_CONTINUATION
			}
			Self::RetireDirectContinuation { object, turn } => {
				args.extend([number(object.0), Argument::Bytes(turn.to_vec())]);
				RETIRE_DIRECT_CONTINUATION
			}
			Self::Settle { call, outcome } => {
				args.push(number(call.0));
				match outcome {
					Ok(outcome) => {
						args.push(Argument::Bytes(outcome.to_vec()));
						SETTLE
					}
					Err(why) => {
						args.push(Argument::String((*why).into()));
						REFUSE
					}
				}
			}
		};
		(verb, args)
	}

	pub fn read(verb: Option<&str>, args: &'a [Argument]) -> Result<Self, Invalid> {
		Ok(match (Self::verb(verb)?, args) {
			(ATTACH, [Argument::Reference(inbox)]) => Self::Attach { inbox },
			(OPEN, [Argument::String(kind), Argument::Bytes(state), under @ ..]) => Self::Open {
				kind,
				state,
				under: match under {
					[] => None,
					[parent, held] => Some((ObjectId(read_number(parent)?), read_held(held)?)),
					_ => return Err(Invalid::Arguments),
				},
			},
			(CHANGE, [object, Argument::Bytes(change)]) => Self::Change {
				object: ObjectId(read_number(object)?),
				change,
			},
			(WITHDRAW, [object]) => Self::Withdraw {
				object: ObjectId(read_number(object)?),
			},
			(LINK, [object, held, target]) => Self::Link {
				object: ObjectId(read_number(object)?),
				held: read_held(held)?,
				target: ObjectId(read_number(target)?),
			},
			(SHARE, [object, rest @ ..]) => {
				let (named, rest) = match rest {
					[Argument::Bytes(secret), rest @ ..] => (
						Some(secret.as_slice().try_into().map_err(|_| Invalid::Arguments)?),
						rest,
					),
					_ => (None, rest),
				};
				let [Argument::String(detail), words @ ..] = rest else {
					return Err(Invalid::Arguments);
				};
				let words = words.iter().map(read_word).collect::<Result<Vec<_>, _>>()?;
				Self::Share {
					object: ObjectId(read_number(object)?),
					shown: Share {
						detail: Detail::named(detail).ok_or(Invalid::Arguments)?,
						controls: Controls::new(words).ok_or(Invalid::Arguments)?,
					},
					named,
				}
			}
			(SHARE_LIFETIME, [share, Argument::Reference(inbox)]) => Self::ShareLifetime {
				inbox,
				share: ShareId(read_number(share)?),
			},
			(UNSHARE, [share]) => Self::Unshare {
				share: ShareId(read_number(share)?),
			},
			(verb @ (REGISTER_DIRECT_CONTINUATION | RETIRE_DIRECT_CONTINUATION), [object, Argument::Bytes(turn)]) => {
				let object = ObjectId(read_number(object)?);
				let turn = turn.as_slice().try_into().map_err(|_| Invalid::Arguments)?;
				if verb == REGISTER_DIRECT_CONTINUATION {
					Self::RegisterDirectContinuation { object, turn }
				} else {
					Self::RetireDirectContinuation { object, turn }
				}
			}
			(SETTLE, [call, Argument::Bytes(outcome)]) => Self::Settle {
				call: CallId(read_number(call)?),
				outcome: Ok(outcome),
			},
			(REFUSE, [call, Argument::String(why)]) => Self::Settle {
				call: CallId(read_number(call)?),
				outcome: Err(why),
			},
			_ => return Err(Invalid::Arguments),
		})
	}
}

/// The answer to an open: the object's number.
pub fn opened(object: ObjectId) -> Argument {
	number(object.0)
}
pub fn read_opened(answer: &Argument) -> Result<ObjectId, Invalid> {
	read_number(answer).map(ObjectId)
}

/// The answer to a share: its number, and the name its link is made of
/// beside the locator the process reached the session by.
pub fn shared(share: ShareId, name: String) -> Argument {
	Argument::List(vec![number(share.0), Argument::String(name)])
}
pub fn read_shared(answer: &Argument) -> Result<(ShareId, &str), Invalid> {
	let Argument::List(parts) = answer else {
		return Err(Invalid::Arguments);
	};
	let [share, Argument::String(name)] = parts.as_slice() else {
		return Err(Invalid::Arguments);
	};
	Ok((ShareId(read_number(share)?), name))
}

/// One call of a control, as the session sends it to its process's inbox.
pub fn call(call: &Call) -> Vec<Argument> {
	vec![
		number(call.id.0),
		number(call.share.0),
		number(call.object.0),
		number(call.control.0.into()),
		Argument::String(call.verb.as_str().into()),
		Argument::Bytes(call.body.clone()),
	]
}
pub fn read_call(args: &[Argument]) -> Result<Call, Invalid> {
	let [id, share, object, control, verb, Argument::Bytes(body)] = args else {
		return Err(Invalid::Arguments);
	};
	Ok(Call {
		id: CallId(read_number(id)?),
		share: ShareId(read_number(share)?),
		object: ObjectId(read_number(object)?),
		control: read_held(control)?,
		verb: read_word(verb)?,
		body: body.clone(),
	})
}

/// The outcome a control's call settled with, as its caller is answered.
pub fn outcome(bytes: &[u8]) -> Argument {
	Argument::Bytes(bytes.to_vec())
}
/// Read the answer to a control's call.
pub fn read_outcome(answer: Argument) -> Result<Vec<u8>, Invalid> {
	match answer {
		Argument::Bytes(bytes) => Ok(bytes),
		_ => Err(Invalid::Arguments),
	}
}

/// What a reader asks through a link or a reference beside a send.
#[derive(Clone, Debug, PartialEq)]
pub enum FromReader<'a> {
	/// Follow the object at a depth. Its sends go to `inbox`.
	Follow { depth: Depth, inbox: &'a Ref },
	/// End each follow whose sends go to `inbox`. The answer is whether one
	/// ended.
	Unfollow { inbox: &'a Ref },
	/// Call the control. The answer is its outcome.
	Call { verb: Word, body: &'a [u8] },
}

impl<'a> FromReader<'a> {
	pub fn write(&self) -> (&'static str, Vec<Argument>) {
		match self {
			Self::Follow { depth, inbox } => {
				let depth = Argument::String(depth.word().into());
				(FOLLOW, vec![depth, Argument::Reference((*inbox).clone())])
			}
			Self::Unfollow { inbox } => (UNFOLLOW, vec![Argument::Reference((*inbox).clone())]),
			Self::Call { verb, body } => {
				let verb = Argument::String(verb.as_str().into());
				(CALL, vec![verb, Argument::Bytes(body.to_vec())])
			}
		}
	}
	pub fn read(verb: Option<&str>, args: &'a [Argument]) -> Result<Self, Invalid> {
		match (verb, args) {
			(Some(FOLLOW), [Argument::String(depth), Argument::Reference(inbox)]) => Ok(Self::Follow {
				depth: Depth::named(depth).ok_or(Invalid::Arguments)?,
				inbox,
			}),
			(Some(UNFOLLOW), [Argument::Reference(inbox)]) => Ok(Self::Unfollow { inbox }),
			(Some(CALL), [verb, Argument::Bytes(body)]) => Ok(Self::Call {
				verb: read_word(verb)?,
				body,
			}),
			(Some(FOLLOW | UNFOLLOW | CALL), _) => Err(Invalid::Arguments),
			_ => Err(Invalid::Verb),
		}
	}
}

/// One page of a send and whether it is the last. It is written once and
/// goes to each reader of the send.
pub struct Page(Vec<Argument>);
impl Page {
	pub fn new(bytes: &[u8], last: bool) -> Self {
		Self(vec![Argument::Bytes(bytes.to_vec()), Argument::Boolean(last)])
	}
	/// The page for one reader, with the references that go beside it. Only
	/// a last page carries any.
	pub fn beside(&mut self, references: &[Ref]) -> &[Argument] {
		self.0.truncate(2);
		self.0.extend(references.iter().cloned().map(Argument::Reference));
		&self.0
	}
}
pub fn read_page(args: &[Argument]) -> Result<(&[u8], bool, Vec<Ref>), Invalid> {
	let [Argument::Bytes(bytes), Argument::Boolean(last), beside @ ..] = args else {
		return Err(Invalid::Arguments);
	};
	let reference = |value: &Argument| match value {
		Argument::Reference(reference) => Ok(reference.clone()),
		_ => Err(Invalid::Arguments),
	};
	let beside = beside.iter().map(reference).collect::<Result<Vec<_>, _>>()?;
	Ok((bytes, *last, beside))
}

/// What a view asks of its follow.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FromView<'a> {
	/// Read the object once it is worth reading again. The answer is a
	/// view, or nothing when it did not change in the time a read waits.
	Read,
	/// Let the follow go.
	Release,
	/// Call the control the copy names by a number. The answer is the
	/// outcome its host gave.
	Call {
		stamp: ControlStamp,
		control: Held,
		verb: Word,
		body: &'a [u8],
	},
}
impl<'a> FromView<'a> {
	/// What a follow that only reads takes.
	pub const READS: &'static [&'static str] = &[READ, RELEASE];
	/// What a follow that calls controls takes.
	pub const CALLS: &'static [&'static str] = &[READ, RELEASE, CALL];

	pub fn write(&self) -> (&'static str, Vec<Argument>) {
		match self {
			Self::Read => (READ, Vec::new()),
			Self::Release => (RELEASE, Vec::new()),
			Self::Call {
				stamp,
				control,
				verb,
				body,
			} => {
				let verb = Argument::String(verb.as_str().into());
				(
					CALL,
					vec![
						write_stamp(stamp.words()),
						number(control.0.into()),
						verb,
						Argument::Bytes(body.to_vec()),
					],
				)
			}
		}
	}
	pub fn read(verb: Option<&str>, args: &'a [Argument]) -> Result<Self, Invalid> {
		match (verb, args) {
			(Some(READ), []) => Ok(Self::Read),
			(Some(RELEASE), []) => Ok(Self::Release),
			(Some(CALL), [stamp, control, verb, Argument::Bytes(body)]) => Ok(Self::Call {
				stamp: ControlStamp::from_words(read_stamp(stamp)?),
				control: read_held(control)?,
				verb: read_word(verb)?,
				body,
			}),
			(Some(READ | RELEASE | CALL), _) => Err(Invalid::Arguments),
			_ => Err(Invalid::Verb),
		}
	}
}

/// What a view names to follow: a line's link and a depth, then each step
/// beneath it as a number and a kind.
pub fn wanted(wanted: &Wanted, parent: Option<ChildStamp>) -> Vec<Argument> {
	let text = |text: &str| Argument::String(text.into());
	let linked = [wanted.root_kind().as_str(), wanted.link(), wanted.depth().word()].map(text);
	let under = wanted.path().iter().flat_map(|opened| {
		let number = number(u64::from(opened.number.0));
		[number, text(opened.kind.as_str())]
	});
	linked
		.into_iter()
		.chain([parent.map_or(Argument::Void, |stamp| write_stamp(stamp.words()))])
		.chain(under)
		.collect()
}
/// Read what a view names. Its kind and link are held to what a line may
/// carry, so a session follows nothing a line could not link, and its
/// steps to `MAX_UNDER`.
pub fn read_wanted(args: &[Argument]) -> Result<(Wanted, Option<ChildStamp>), Invalid> {
	let [
		Argument::String(kind),
		Argument::String(link),
		Argument::String(depth),
		parent,
		under @ ..,
	] = args
	else {
		return Err(Invalid::Arguments);
	};
	let linked = Wanted::new(kind, link, depth).map_err(|_| Invalid::Arguments);
	let (steps, []) = under.as_chunks::<2>() else {
		return Err(Invalid::Arguments);
	};
	let wanted = steps.iter().try_fold(linked?, |wanted, [number, kind]| {
		let kind = kind.as_str().ok_or(Invalid::Arguments)?;
		wanted.under(read_held(number)?, kind).map_err(|_| Invalid::Arguments)
	})?;
	let parent = match parent {
		Argument::Void if steps.is_empty() => None,
		stamp if !steps.is_empty() => Some(ChildStamp::from_words(read_stamp(stamp)?)),
		_ => return Err(Invalid::Arguments),
	};
	Ok((wanted, parent))
}

/// One object as a follow answers a read: why it stopped, if it did, and
/// its copy's revision and state, if there is a copy.
pub fn view(view: View) -> Argument {
	let stopped = view.stopped.map(|stopped| Argument::String(stopped.word().into()));
	let copy = view
		.copy
		.map(|copy| Argument::List(vec![number(copy.revision), Argument::Bytes(copy.state)]));
	Argument::List(vec![
		stopped.unwrap_or(Argument::Void),
		copy.unwrap_or(Argument::Void),
		view.current.map_or(Argument::Void, |stamp| write_stamp(stamp.words())),
		view.children.map_or(Argument::Void, |stamp| write_stamp(stamp.words())),
	])
}
/// Read a follow's answer to a read. Nothing means the object did not
/// change while the read waited.
pub fn read_view(answer: Argument) -> Result<Option<View>, Invalid> {
	let parts = match answer {
		Argument::Void => return Ok(None),
		Argument::List(parts) => parts,
		_ => return Err(Invalid::Arguments),
	};
	let [stopped, copy, current, children] = <[Argument; 4]>::try_from(parts).map_err(|_| Invalid::Arguments)?;
	let stopped = match &stopped {
		Argument::Void => None,
		Argument::String(word) => Some(Stopped::named(word).ok_or(Invalid::Arguments)?),
		_ => return Err(Invalid::Arguments),
	};
	let copy = match copy {
		Argument::Void => None,
		Argument::List(copy) => {
			let [revision, Argument::Bytes(state)] = <[Argument; 2]>::try_from(copy).map_err(|_| Invalid::Arguments)?
			else {
				return Err(Invalid::Arguments);
			};
			let revision = read_number(&revision)?;
			Some(Snapshot { revision, state })
		}
		_ => return Err(Invalid::Arguments),
	};
	let optional = |stamp: Argument| match stamp {
		Argument::Void => Ok(None),
		stamp => read_stamp(&stamp).map(Some),
	};
	let current = optional(current)?.map(ControlStamp::from_words);
	let children = optional(children)?.map(ChildStamp::from_words);
	if copy.is_none() && (current.is_some() || children.is_some()) || stopped.is_some() && current.is_some() {
		return Err(Invalid::Arguments);
	}
	Ok(Some(View {
		stopped,
		copy,
		current,
		children,
	}))
}

fn write_stamp(stamp: [u64; 3]) -> Argument {
	Argument::List(stamp.into_iter().map(number).collect())
}

fn read_stamp(stamp: &Argument) -> Result<[u64; 3], Invalid> {
	let Argument::List(parts) = stamp else {
		return Err(Invalid::Arguments);
	};
	let [id, attempt, issued] = parts.as_slice() else {
		return Err(Invalid::Arguments);
	};
	Ok([read_number(id)?, read_number(attempt)?, read_number(issued)?])
}

#[cfg(test)]
mod tests;
