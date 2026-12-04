//! A reader's inbox: every message the session that hosts a live object
//! sends a follower.
//!
//! A host is not trusted. What arrives is read here and handed to the
//! reading that holds the follower's copy, which retires on anything that
//! is no message a follower takes.
use super::{ENDED, Invalid, SEND, read_page};
use glowcap::{Argument, Ref};
use rooms_application::live::followed::Told;

/// Read one message sent to a reader's inbox.
pub fn told<'a>(verb: Option<&str>, args: &'a [Argument]) -> Result<Told<'a, Ref>, Invalid> {
	match verb {
		Some(ENDED) => match args {
			[Argument::String(why)] => Ok(Told::Ended { why }),
			_ => Err(Invalid::Arguments),
		},
		Some(SEND) => read_page(args).map(|(page, last, beside)| Told::Send { page, last, beside }),
		_ => Err(Invalid::Verb),
	}
}

#[cfg(test)]
mod tests {
	use super::super::{Page, ended};
	use super::*;
	use rooms_application::live::{
		Sent, Snapshot,
		followed::{Reading, Took},
		kind::Kind,
		terminal::{Size, Terminal},
	};

	#[test]
	fn an_inbox_reads_each_message_a_follower_takes_and_nothing_else() {
		let state = Terminal::new("build".into(), "make".into(), Size::DEFAULT, None).unwrap();
		let bytes = Sent::Snapshot(Snapshot { revision: 3, state }).encode().unwrap();
		let mut reading = Reading::<Ref>::new(&Kind::of::<Terminal>());
		let mut page = Page::new(&bytes, true);
		assert_eq!(reading.take(told(Some(SEND), page.beside(&[]))), Ok(Took::Moved));
		let why = ended("that share has been withdrawn");
		assert_eq!(
			reading.take(told(Some(ENDED), &why)),
			Ok(Took::Ended("that share has been withdrawn"))
		);
		assert_eq!(reading.copy().revision(), Some(3));

		let refused = |verb, args: &[Argument]| told(verb, args).err();
		assert_eq!(refused(Some("write"), &[]), Some(Invalid::Verb));
		assert_eq!(refused(None, &[]), Some(Invalid::Verb));
		assert_eq!(refused(Some(SEND), &[]), Some(Invalid::Arguments));
		assert_eq!(refused(Some(ENDED), &[]), Some(Invalid::Arguments));
		assert_eq!(refused(Some(ENDED), &[Argument::Void]), Some(Invalid::Arguments));
	}
}
