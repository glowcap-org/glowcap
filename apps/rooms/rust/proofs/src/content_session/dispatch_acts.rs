//! A `say` to a direct peer carries an act and its author's number, and a
//! value that is not exactly an act is refused before any effect.
use super::*;
use crate::arguments::Arg;
use rooms_application::{
	content::session::dispatch::{Dispatch, Refusal},
	direct::{self, Notice},
	room::{act::Act, message::LineId},
	session::command::Request,
};

fn dispatch(args: &[&str]) -> Result<Dispatch, Refusal> {
	let mut wire = vec![Arg::Text("effect".into()), Arg::Integer(1), Arg::Text("say".into())];
	wire.extend(args.iter().map(|s| Arg::Text((*s).into())));
	Dispatch::parse(&Request::parse(&wire).unwrap())
}

pub(super) fn wired(args: &[rooms_application::session::effect::Argument]) -> Vec<Arg> {
	use rooms_application::session::effect::Argument;
	args.iter()
		.map(|arg| match arg {
			Argument::Boolean(value) => Arg::Boolean(*value),
			other => Arg::Text(other.text().unwrap().into()),
		})
		.collect()
}

pub fn run(intent: &workspace::Intent) {
	let on = concat!("oca", "pn://abc.tcp-testing-only/s/one");
	let act = Act::new(on, "stop", b"").unwrap();
	let encoded = act.encode();
	let mut said = dispatch(&["direct", "halt", "[]", "", &encoded]).unwrap();
	said.numbered(LineId::new(12).unwrap());
	let (_, sent) = said.bind(intent).unwrap();
	assert_eq!(sent.verb, direct::DM);
	let wire = wired(&sent.args);
	assert!(
		matches!(wire[1], Arg::Boolean(false)),
		"a route with no reply says false"
	);
	let Ok(Notice::Message {
		text,
		act: read_act,
		number,
		..
	}) = direct::read(direct::DM, &wire)
	else {
		panic!("a direct line reads as a message");
	};
	assert_eq!((text, read_act, number), ("halt", Some(act), LineId::new(12)));
	// A line without a number or an act sends no more than its text.
	let (_, plain) = dispatch(&["direct", "hello"]).unwrap().bind(intent).unwrap();
	assert_eq!(plain.args, ["hello"]);
	// A plain line that is numbered carries the number after a `false` reply
	// slot, and the receiver reads the slot as no reply.
	let mut numbered = dispatch(&["direct", "hello"]).unwrap();
	numbered.numbered(LineId::new(7).unwrap());
	let (_, sent) = numbered.bind(intent).unwrap();
	let wire = wired(&sent.args);
	assert!(matches!(wire[1], Arg::Boolean(false)));
	let Ok(Notice::Message {
		text, reply, number, ..
	}) = direct::read(direct::DM, &wire)
	else {
		panic!("a numbered plain line reads as a message");
	};
	assert_eq!((text, reply.is_none(), number), ("hello", true, LineId::new(7)));
	// An act that does not read refuses the line before it binds anything.
	for bad in [
		"",
		"{}",
		"[1,2,3]",
		r#"["https://example.com/","stop",""]"#,
		r#"["x","kill",""]"#,
	] {
		let said = dispatch(&["direct", "halt", "[]", "", bad]);
		if bad.is_empty() {
			assert!(said.is_ok(), "an empty act part says no act");
		} else {
			assert!(said.is_err(), "{bad}");
		}
	}
}
