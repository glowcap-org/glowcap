//! Raw calls deliberately retain the same input and request as the generated
//! wrapper. These are compared paths, not a second production receipt owner.
use crate::observation;
use crate::peer::{Pair, State};
#[cfg(feature = "generated-client")]
use crate::{callbacks, creation};
use glowcap::{Argument, Ref, Session};
use std::rc::Rc;

pub const INPUT: &str = "benchmark input";
#[derive(Clone, Copy, Debug)]
pub enum Client {
	#[cfg(feature = "raw-client")]
	Raw,
	#[cfg(feature = "generated-client")]
	Generated,
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Row {
	Observation,
	Refusal,
	Ordinary,
	Preparation,
	Submission,
	Replay,
	Wide,
	WideReply,
}
impl Row {
	/// The wide rows have no generated wrapper, so only the raw client runs them.
	pub fn has_generated_call(self) -> bool {
		!matches!(self, Self::Wide | Self::WideReply)
	}
	pub const ALL: [Self; 8] = [
		Self::Ordinary,
		Self::Observation,
		Self::Refusal,
		Self::Preparation,
		Self::Submission,
		Self::Replay,
		Self::Wide,
		Self::WideReply,
	];
	pub fn name(self) -> &'static str {
		match self {
			Self::Observation => "observation",
			Self::Refusal => "refusal",
			Self::Ordinary => "ordinary",
			Self::Preparation => "preparation",
			Self::Submission => "submission",
			Self::Replay => "replay",
			Self::Wide => "wide",
			Self::WideReply => "wide-reply",
		}
	}
}
impl Client {
	pub const ALL: &'static [Self] = &[
		#[cfg(feature = "raw-client")]
		Self::Raw,
		#[cfg(feature = "generated-client")]
		Self::Generated,
	];
	pub fn name(self) -> &'static str {
		match self {
			#[cfg(feature = "raw-client")]
			Self::Raw => "raw",
			#[cfg(feature = "generated-client")]
			Self::Generated => "generated",
		}
	}
}

#[cfg(feature = "raw-client")]
pub struct RawPrepared {
	session: Rc<Session>,
	target: Ref,
	arguments: Vec<Argument>,
}
/// One call whose arguments are wide and carry no capability. The served
/// behavior is the cost under test, so only the raw client runs it, through
/// the raw session call.
pub struct WideCall {
	session: Rc<Session>,
	target: Ref,
	arguments: Vec<Argument>,
}
/// A list of 256 elements with one string among integers, so it never rides
/// the integer-run encoding, a struct of 16 string fields, and a list nested
/// three deep.
pub fn wide_arguments() -> Vec<Argument> {
	let mut list: Vec<Argument> = (0..255).map(Argument::Integer).collect();
	list.push(Argument::String("tail".into()));
	let fields = (0..16)
		.map(|n| (format!("field{n:02}"), Argument::String(format!("value-{n:02}"))))
		.collect();
	let nested = Argument::List(vec![Argument::List(vec![Argument::List(vec![
		Argument::Integer(1),
		Argument::String("leaf".into()),
	])])]);
	vec![Argument::List(list), Argument::Struct(fields), nested]
}
/// The served shape check: constant time, so the profiled window stays the
/// delivery and not the assertion.
pub fn check_wide(args: &[Argument]) {
	assert_eq!(args.len(), 3);
	assert!(matches!(&args[0], Argument::List(items) if items.len() == 256));
	assert!(matches!(&args[1], Argument::Struct(fields) if fields.len() == 16));
	assert!(
		matches!(&args[2], Argument::List(outer) if matches!(&outer[..], [Argument::List(middle)] if matches!(&middle[..], [Argument::List(inner)] if inner.len() == 2)))
	);
}

/// The reply a served call returns for the wide-reply row: one 64 KiB bytes
/// leaf and a struct of 16 strings, with no capability.
pub fn wide_reply() -> Argument {
	let fields = (0..16)
		.map(|n| (format!("field{n:02}"), Argument::String(format!("value-{n:02}"))))
		.collect();
	Argument::List(vec![
		Argument::Bytes(vec![0x5a; WIDE_REPLY_BYTES]),
		Argument::Struct(fields),
	])
}
pub const WIDE_REPLY_BYTES: usize = 64 * 1024;
/// The client shape check: constant time, so the profiled window stays the
/// call and not the assertion.
pub fn check_wide_reply(reply: &Argument) {
	let Argument::List(items) = reply else {
		panic!("expected a wide reply list")
	};
	assert!(
		matches!(&items[..], [Argument::Bytes(bytes), Argument::Struct(fields)] if bytes.len() == WIDE_REPLY_BYTES && fields.len() == 16)
	);
}

pub enum Prepared {
	Wide(WideCall),
	#[cfg(feature = "raw-client")]
	Raw(RawPrepared),
	#[cfg(feature = "generated-client")]
	Generated(creation::PreparedMutation<Ref>),
}
impl Prepared {
	pub async fn submit(&self) -> Ref {
		match self {
			Self::Wide(_) => panic!("a wide call is not a mutation"),
			#[cfg(feature = "raw-client")]
			Self::Raw(request) => {
				let result = request
					.session
					.send(&request.target, "mutate", &request.arguments)
					.with_owned_outcome()
					.await
					.unwrap();
				let Argument::Reference(child) = result else {
					panic!("expected child")
				};
				child
			}
			#[cfg(feature = "generated-client")]
			Self::Generated(request) => request.submit().await.unwrap(),
		}
	}
}

async fn prepare(pair: &Pair, client: Client) -> Prepared {
	let session = pair.connection.client.clone();
	let target = pair.target.clone();
	match client {
		#[cfg(feature = "generated-client")]
		Client::Generated => Prepared::Generated(creation::prepare_add(session, target, INPUT).unwrap().await.unwrap()),
		#[cfg(feature = "raw-client")]
		Client::Raw => {
			assert!(!INPUT.is_empty() && INPUT.len() <= 4096);
			let snapshot = INPUT.to_owned();
			let target = target.retain_for(&session.host()).unwrap();
			let reply = session
				.send(&target, "mutation-sequence", &[])
				.with_owned_outcome()
				.await
				.unwrap();
			let sequence = reply.as_i64().filter(|n| *n > 0).unwrap();
			Prepared::Raw(RawPrepared {
				session,
				target,
				arguments: vec![sequence.into(), "add".into(), snapshot.into()],
			})
		}
	}
}

pub enum ResultValue {
	Observation(Option<observation::Reading>),
	Void(Argument),
	Reply(Argument),
	Text(String),
	Prepared(Prepared),
	Child(Ref),
}
// Submission and replay begin with preparation outside their measured window.
// Preparation owns its result through the end snapshot before cleanup.
pub async fn setup(pair: &Pair, client: Client, row: Row) -> Option<Prepared> {
	match row {
		Row::Observation | Row::Refusal => {
			pair.effects.borrow_mut().refuse_poll = row == Row::Refusal;
			None
		}
		Row::Ordinary | Row::Preparation | Row::WideReply => None,
		Row::Wide => Some(Prepared::Wide(WideCall {
			session: pair.connection.client.clone(),
			target: pair.target.clone(),
			arguments: wide_arguments(),
		})),
		Row::Submission => Some(prepare(pair, client).await),
		Row::Replay => {
			let request = prepare(pair, client).await;
			let child = request.submit().await;
			drop(child);
			Some(request)
		}
	}
}
pub async fn operation(pair: &Pair, client: Client, row: Row, request: Option<&Prepared>) -> ResultValue {
	match row {
		Row::Observation | Row::Refusal => ResultValue::Observation(observation::poll(pair, client).await),
		Row::Ordinary => ResultValue::Text(match client {
			#[cfg(feature = "raw-client")]
			Client::Raw => {
				let result = pair
					.connection
					.client
					.send(&pair.target, None::<&str>, &[Argument::String(INPUT.to_owned())])
					.with_owned_outcome()
					.await
					.unwrap();
				let Argument::String(text) = result else {
					panic!("expected text")
				};
				text
			}
			#[cfg(feature = "generated-client")]
			Client::Generated => callbacks::invoke_direct(&pair.connection.client, &pair.target, INPUT)
				.await
				.unwrap(),
		}),
		Row::Preparation => ResultValue::Prepared(prepare(pair, client).await),
		Row::Submission | Row::Replay => ResultValue::Child(request.unwrap().submit().await),
		Row::WideReply => ResultValue::Reply(
			pair.connection
				.client
				.send(&pair.target, "wide-reply", &[])
				.await
				.unwrap(),
		),
		Row::Wide => {
			let Some(Prepared::Wide(call)) = request else {
				panic!("wide call not prepared")
			};
			ResultValue::Void(call.session.send(&call.target, "wide", &call.arguments).await.unwrap())
		}
	}
}

pub fn verify(pair: &Pair, row: Row, before: State, result: &ResultValue) {
	let after = state(pair);
	assert_eq!(after.calls - before.calls, 1);
	assert_eq!(after.last_call, Some(row));
	assert_eq!(after.effects - before.effects, usize::from(row == Row::Submission));
	match result {
		ResultValue::Observation(value) => observation::check(value, row == Row::Refusal),
		ResultValue::Void(reply) => assert!(matches!(reply, Argument::Void)),
		ResultValue::Reply(reply) => check_wide_reply(reply),
		ResultValue::Text(text) => assert_eq!(text, "benchmark reply"),
		ResultValue::Prepared(request) => {
			std::hint::black_box(request);
		}
		ResultValue::Child(child) => {
			std::hint::black_box(child);
		}
	}
}
pub fn state(pair: &Pair) -> State {
	pair.effects.borrow().state
}
