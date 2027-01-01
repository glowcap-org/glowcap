//! Hosted subscription fixture and its observable invocation facts.
use super::*;
use rooms_application::directory::creation::SUBSCRIBE_PUBLICATION;
pub(in crate::session_executor) const MEMBER: Schema = Schema {
	id: 0x534d454d42303031,
	version: 1,
	max_payload: 64,
	max_edges: 5,
};
/// The room is listed by a directory that is not its own, which answers a join
/// with the room's entrance.
pub(super) const LISTED: u8 = 32;
struct Upstream {
	joins: Rc<Cell<usize>>,
	acts: Rc<Cell<usize>>,
	notices: Rc<Cell<usize>>,
	retirements: Rc<Cell<usize>>,
	options: u8,
	nickname: std::cell::RefCell<String>,
	standing: std::cell::RefCell<String>,
	standing_calls: Cell<usize>,
	profile: std::cell::RefCell<(String, String)>,
	profile_calls: Cell<usize>,
	/// The refusal the next `away` answers with, if any.
	refuse_standing: Cell<Option<&'static str>>,
	standing_refusals: Cell<usize>,
	/// How many coming joins answer with an unknown outcome.
	break_joins: Cell<usize>,
	refuse_joins: Cell<usize>,
	/// How many coming joins are granted in an answer without the room's
	/// identity, as another version of Rooms gives.
	shorten_joins: Cell<usize>,
	/// Whether the next profile change is lost after it reached the room.
	break_profile: Cell<bool>,
	profile_refusals: Cell<usize>,
}
impl Content for Upstream {
	fn requirement(&self, _: Invocation<'_>) -> Result<Requirement> {
		Requirement::new(&[], &[])
	}
	fn references(&self, input: Invocation<'_>) -> Result<Vec<loam::ReferenceRequest>> {
		Ok(if matches!(input.verb, "subscribe" | "register") {
			(0..3)
				.map(loam::ReferenceRequest::Restore)
				.chain(core::iter::once(loam::ReferenceRequest::SaveLive(
					Ref::try_from(&input.args[if input.verb == "register" { 2 } else { 1 }]).unwrap(),
				)))
				.collect()
		} else if input.verb == SUBSCRIBE_PUBLICATION {
			vec![loam::ReferenceRequest::Restore(0)]
		} else if input.verb == "inbox" {
			vec![loam::ReferenceRequest::Restore(3)]
		} else {
			Vec::new()
		})
	}
	fn invoke(&self, call: &mut Call<'_>, input: Invocation<'_>) -> Result<Argument> {
		match input.verb {
			"away" => {
				let [reason] = input.args else { panic!("one standing") };
				if let Some(refusal) = self.refuse_standing.take() {
					self.standing_refusals.set(self.standing_refusals.get() + 1);
					return Err(loam::refusal(refusal));
				}
				*self.standing.borrow_mut() = reason.as_str().unwrap().into();
				self.standing_calls.set(self.standing_calls.get() + 1);
				Ok(Argument::Void)
			}
			rooms_application::room::profile::SET_PROFILE => {
				assert_eq!(input.payload, b"seat");
				let [kind, about] = input.args else {
					panic!("exact profile")
				};
				if self.break_profile.take() {
					self.profile_refusals.set(self.profile_refusals.get() + 1);
					return Err(loam::refusal("the room lost the profile change"));
				}
				*self.profile.borrow_mut() = (kind.as_str().unwrap().into(), about.as_str().unwrap().into());
				self.profile_calls.set(self.profile_calls.get() + 1);
				Ok(Argument::Void)
			}
			"last-profile" => {
				let profile = self.profile.borrow();
				Ok(Argument::List(vec![
					profile.0.clone().into(),
					profile.1.clone().into(),
					(self.profile_calls.get() as i64).into(),
				]))
			}
			"last-standing" => Ok(self.standing.borrow().clone().into()),
			"standing-count" => Ok((self.standing_calls.get() as i64).into()),
			"refuse-next-standing" => {
				self.refuse_standing
					.set(Some("rate-limited: retry-after-ms=1; scope=room-transient"));
				Ok(Argument::Void)
			}
			// A refusal that names no admission code breaks the promise after
			// the call went out, so whether the room applied it is unknown.
			"break-next-standing" => {
				self.refuse_standing.set(Some("the room lost the standing change"));
				Ok(Argument::Void)
			}
			"standing-refusals" => Ok((self.standing_refusals.get() as i64).into()),
			"break-next-profile" => {
				self.break_profile.set(true);
				Ok(Argument::Void)
			}
			"profile-refusals" => Ok((self.profile_refusals.get() as i64).into()),
			"break-next-joins" => {
				let [count] = input.args else { panic!("one join count") };
				self.break_joins.set(count.as_i64().unwrap().try_into().unwrap());
				Ok(Argument::Void)
			}
			// A refusal the room answers with after the call went out. Its
			// code names a change to wait for, so the same join gets the same
			// answer until then.
			"refuse-next-joins" => {
				let [count] = input.args else { panic!("one join count") };
				self.refuse_joins.set(count.as_i64().unwrap().try_into().unwrap());
				Ok(Argument::Void)
			}
			"shorten-next-joins" => {
				let [count] = input.args else { panic!("one join count") };
				self.shorten_joins.set(count.as_i64().unwrap().try_into().unwrap());
				Ok(Argument::Void)
			}
			"leave-count" => Ok((self.retirements.get() as i64).into()),
			"leave" | "stepOut" => {
				assert_eq!(
					input.payload,
					if self.options == 7 { b"name" } else { b"seat" },
					"retirement must select the exact returned lifetime"
				);
				assert!(input.args.is_empty(), "retirement carries no substitute authority");
				self.retirements.set(self.retirements.get() + 1);
				Ok(Argument::Void)
			}
			"last-nickname" => Ok(self.nickname.borrow().clone().into()),
			"configure" => {
				for field in input.args {
					call.append_reference(&Ref::try_from(field).unwrap())?;
				}
				Ok(Argument::Void)
			}
			SUBSCRIBE_PUBLICATION => {
				assert_eq!(input.payload, b"listing");
				assert_eq!(input.args[0].as_str(), Some("exact-publication"));
				call.disclose(0, false)
			}
			"subscribe" => {
				assert_eq!(
					input.payload, b"entrance",
					"replacement entrance cannot redirect admitted work"
				);
				let [nick, inbox] = input.args else {
					panic!("exact subscription inputs")
				};
				assert!(rooms_application::room::inbox::requested_nick(nick.as_str().unwrap()).is_ok());
				*self.nickname.borrow_mut() = nick.as_str().unwrap().into();
				let inbox = Ref::try_from(inbox).unwrap();
				if input.field_count == 3 {
					call.append_reference(&inbox)?;
				} else {
					call.replace_reference(3, &inbox)?;
				}
				self.joins.set(self.joins.get() + 1);
				if self.options == 6 {
					return Err(loam::refusal("upstream admission has an unknown outcome"));
				}
				if let Some(left) = self.break_joins.get().checked_sub(1) {
					self.break_joins.set(left);
					return Err(loam::refusal("upstream admission has an unknown outcome"));
				}
				if let Some(left) = self.refuse_joins.get().checked_sub(1) {
					self.refuse_joins.set(left);
					return Err(loam::refusal(
						"no-such-room: that room publication is no longer current",
					));
				}
				let mut answer = vec![
					call.disclose(0, false)?,
					if self.options & 16 != 0 {
						"observer"
					} else {
						"participant"
					}
					.into(),
					if self.options & 1 != 0 {
						call.disclose(1, false)?
					} else {
						Argument::Void
					},
					if self.options & 2 != 0 {
						call.disclose(2, false)?
					} else {
						Argument::Void
					},
				];
				if let Some(left) = self.shorten_joins.get().checked_sub(1) {
					self.shorten_joins.set(left);
				} else {
					answer.push("room".into());
				}
				Ok(Argument::List(answer))
			}
			"register" => {
				assert_eq!(input.payload, b"entrance");
				let [nick, locator, Argument::Reference(inbox), allocation] = input.args else {
					panic!("exact registration inputs")
				};
				assert_eq!(nick.as_str(), Some("member"));
				assert_eq!(locator.as_str(), Some("ocapn://member.id"));
				assert_eq!(allocation.as_str(), Some("exact"));
				call.append_reference(inbox)?;
				self.joins.set(self.joins.get() + 1);
				if let Some(left) = self.break_joins.get().checked_sub(1) {
					self.break_joins.set(left);
					return Err(loam::refusal("upstream registration has an unknown outcome"));
				}
				Ok(Argument::List(vec![
					"member".into(),
					"00000000-0000-4000-8000-000000000001".into(),
					call.disclose(0, false)?,
				]))
			}
			"inbox" => call.disclose(3, false),
			"notify" => {
				assert_eq!(
					input.payload, b"inbox",
					"replacement inbox cannot receive original notices"
				);
				self.notices.set(self.notices.get() + 1);
				Ok(Argument::Void)
			}
			"typing" | "setSubject" | rooms_application::room::correlation::POST => {
				self.acts.set(self.acts.get() + 1);
				Ok(Argument::Void)
			}
			_ => Err(loam::refusal("unsupported membership fixture method")),
		}
	}
}
pub(in crate::session_executor) fn registration(
	joins: Rc<Cell<usize>>,
	acts: Rc<Cell<usize>>,
	notices: Rc<Cell<usize>>,
	options: u8,
) -> Registration {
	registration_with_retirement(joins, acts, notices, options, Rc::new(Cell::new(0)))
}
pub(in crate::session_executor) fn registration_with_retirement(
	joins: Rc<Cell<usize>>,
	acts: Rc<Cell<usize>>,
	notices: Rc<Cell<usize>>,
	options: u8,
	retirements: Rc<Cell<usize>>,
) -> Registration {
	Registration {
		schema: MEMBER.id,
		version: 1,
		graph: None,
		methods: [
			"inbox",
			"typing",
			"setSubject",
			"notify",
			rooms_application::room::correlation::POST,
			"last-nickname",
			rooms_application::room::profile::SET_PROFILE,
			"last-profile",
			"away",
			"last-standing",
			"standing-count",
			"refuse-next-standing",
			"break-next-standing",
			"standing-refusals",
			"break-next-joins",
			"refuse-next-joins",
			"shorten-next-joins",
			"leave-count",
			"break-next-profile",
			"profile-refusals",
		]
		.into_iter()
		.map(|verb| Method {
			verb: verb.into(),
			retry: Retry::ReadOnly,
		})
		.chain(["leave", "stepOut"].into_iter().map(|verb| Method {
			verb: verb.into(),
			retry: Retry::Idempotent,
		}))
		.chain(core::iter::once(Method {
			verb: "configure".into(),
			retry: Retry::Idempotent,
		}))
		.chain(core::iter::once(Method {
			verb: "subscribe".into(),
			retry: Retry::Idempotent,
		}))
		.chain(core::iter::once(Method {
			verb: SUBSCRIBE_PUBLICATION.into(),
			retry: Retry::ReadOnly,
		}))
		.chain(core::iter::once(Method {
			verb: "register".into(),
			retry: Retry::Idempotent,
		}))
		.collect(),
		content: Box::new(Upstream {
			joins,
			acts,
			notices,
			retirements,
			options,
			nickname: Default::default(),
			standing: Default::default(),
			standing_calls: Cell::new(0),
			profile: Default::default(),
			profile_calls: Cell::new(0),
			refuse_standing: Cell::new(None),
			standing_refusals: Cell::new(0),
			break_joins: Cell::new(0),
			refuse_joins: Cell::new(0),
			shorten_joins: Cell::new(0),
			break_profile: Cell::new(false),
			profile_refusals: Cell::new(0),
		}),
	}
}
