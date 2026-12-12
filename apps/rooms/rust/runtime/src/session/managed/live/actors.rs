//! The actors a process and a reader ask through. A turn reads what was
//! asked and queues it with the connection it arrived over. It changes
//! nothing itself.
use super::{Asker, Connection, Job, Owner, job};
use glowcap::Argument;
use rooms_application::live::hosting::{Call, Reach, Refusal};
use rooms_glowcap::{
	client::{Deadline, Tasks},
	live::{FromProcess, FromReader},
};
use std::rc::Weak;

type Turn = Result<Argument, String>;

/// A desk: the actor the process under one access asks at. The session
/// answers that access a view of it that admits each call under the access.
pub(super) fn process<P: Tasks + Deadline + Clone + 'static>(
	owner: Weak<Owner<P>>,
	desk: u64,
) -> impl FnMut(Option<&str>, &[Argument]) -> Turn {
	move |verb, args| {
		let owner = owner.upgrade().ok_or(Refusal::Closed)?;
		let verb = FromProcess::verb(verb)?;
		owner.room(&Asker::Desk(desk)).map_err(job::admission_line)?;
		let from = glowcap::current_session().map_err(|error| error.to_string())?;
		let (answer, args) = (owner.answering()?, args.to_vec());
		owner.push(Job::Process {
			desk,
			from,
			verb,
			args,
			answer,
		});
		Ok(Argument::Void)
	}
}

/// What a share's link names, and what a reference beside a send is: an
/// actor that asks the table for one reach and nothing past it. A link's
/// reach moves to the share that replaces its share.
pub(super) fn reader<P: Tasks + Deadline + Clone + 'static>(
	owner: Weak<Owner<P>>,
	reach: impl Fn() -> Reach + 'static,
) -> impl FnMut(Option<&str>, &[Argument]) -> Turn {
	move |verb, args| {
		let reach = reach();
		let owner = owner.upgrade().ok_or(Refusal::Closed)?;
		let asked = FromReader::read(verb, args)?;
		let from = glowcap::current_session().map_err(|error| error.to_string())?;
		owner.room(&Asker::Reader(from.as_ref().map(Connection)))?;
		let job = match asked {
			FromReader::Follow { depth, inbox } => {
				let (inbox, answer) = (inbox.clone(), owner.answering()?);
				Job::Follow {
					reach,
					depth,
					inbox,
					from,
					answer,
				}
			}
			FromReader::Unfollow { inbox } => {
				let (inbox, answer) = (inbox.clone(), Some(owner.answering()?));
				Job::Unfollow {
					reach,
					inbox,
					from,
					answer,
				}
			}
			FromReader::Call { verb, body } => {
				// Refused here, before the body is copied to wait in the queue.
				Call::fits(body.len())?;
				let (body, answer) = (body.to_vec(), owner.answering()?);
				Job::Call {
					reach,
					verb,
					body,
					from,
					answer,
				}
			}
		};
		owner.push(job);
		Ok(Argument::Void)
	}
}

/// A private observation for one publication. The owner settles its one
/// accepted wait when its exact share stops serving the room.
pub(super) fn lifetime<P: Tasks + Deadline + Clone + 'static>(
	owner: Weak<Owner<P>>,
	lifetime: super::ShareLifetime,
) -> impl FnMut(Option<&str>, &[Argument]) -> Turn {
	move |verb, args| {
		if verb != Some(rooms_application::room::threads::LIFETIME_ENDED) || !args.is_empty() {
			return Err("a share lifetime only accepts a wait with no arguments".into());
		}
		let Some(owner) = owner.upgrade() else {
			return Ok(Argument::Void);
		};
		// A lifetime that is not its share's current one has ended, and is
		// answered so here rather than wait in the queue.
		if !owner.table.borrow().observes(lifetime) {
			return Ok(Argument::Void);
		}
		owner.room(&Asker::Lifetime(lifetime))?;
		let answer = owner.answering()?;
		owner.push(Job::Lifetime { lifetime, answer });
		Ok(Argument::Void)
	}
}
