//! Hosted subscription fixture and its observable invocation facts.
use super::*;
pub(in crate::session_executor) const MEMBER: Schema = Schema {
	id: 0x534d454d42303031,
	version: 1,
	max_payload: 64,
	max_edges: 6,
};
/// The field a registration's inbox takes. Three restored fields and the room
/// inbox come first.
const REGISTERED_INBOX: usize = 4;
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
	/// How many coming joins seat the member and answer with nothing the
	/// member can read, as a join whose answer was lost.
	land_joins: Cell<usize>,
	/// How many seats landed joins hold that no answer disclosed. A join
	/// that answers takes the connection's seat, so none stays unseen.
	unseen_seats: Cell<usize>,
	/// The join token of the seat the connection holds, answered or not. A
	/// join replaces the seat and its token. A leave through the entrance
	/// gives the seat up only when it names that token.
	seated: std::cell::RefCell<Option<String>>,
	/// Whether the seat was taken through the directory by publication, so
	/// its leave goes to the directory as `leavePublication` and the
	/// directory knows no plain `leave`.
	by_publication: Cell<bool>,
	/// How many leaves through the entrance the room answered.
	entrance_leaves: Cell<usize>,
	/// How many coming registrations answer with an unknown outcome.
	break_registrations: Cell<usize>,
	/// How many coming leaves the room refuses as busy, a refusal a later
	/// leave can get past.
	refuse_leaves: Cell<usize>,
	/// How many coming leaves the room refuses with a coded refusal no later
	/// leave gets past.
	forget_leaves: Cell<usize>,
	/// How the room answers the next seat leave when the seat is already
	/// gone: a moderator asked the member out, or the room ended.
	seat_gone: Cell<Option<&'static str>>,
	/// The name the last registration filed.
	registered: std::cell::RefCell<String>,
	/// Whether the next profile change is lost after it reached the room.
	break_profile: Cell<bool>,
	profile_refusals: Cell<usize>,
}
impl Upstream {
	/// The refusal the room answers the next leave with, if any.
	fn refused_leave(&self) -> Option<glowcap::Error> {
		if let Some(left) = self.forget_leaves.get().checked_sub(1) {
			self.forget_leaves.set(left);
			return Some(loam::refusal(
				rooms_application::failure::FailureCode::InvitationEnded.line("this room invitation has ended"),
			));
		}
		let left = self.refuse_leaves.get().checked_sub(1)?;
		self.refuse_leaves.set(left);
		Some(loam::refusal(
			rooms_application::failure::FailureCode::AdmissionBusy.line("the room is leaving other members"),
		))
	}
}
impl Content for Upstream {
	fn requirement(&self, _: Invocation<'_>) -> Result<Requirement> {
		Requirement::new(&[], &[])
	}
	fn references(&self, input: Invocation<'_>) -> Result<Vec<loam::ReferenceRequest>> {
		Ok(
			if matches!(input.verb, "subscribe" | "subscribePublication" | "register") {
				let inbox = match input.verb {
					"subscribe" => 1,
					_ => 2,
				};
				(0..3)
					.map(loam::ReferenceRequest::Restore)
					.chain(core::iter::once(loam::ReferenceRequest::SaveLive(
						Ref::try_from(&input.args[inbox]).unwrap(),
					)))
					.collect()
			} else if input.verb == "inbox" {
				vec![loam::ReferenceRequest::Restore(3)]
			} else {
				Vec::new()
			},
		)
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
			"break-next-joins"
			| "land-next-joins"
			| "break-next-registrations"
			| "refuse-next-leaves"
			| "forget-next-leaves" => {
				let [count] = input.args else { panic!("one count") };
				match input.verb {
					"break-next-joins" => &self.break_joins,
					"land-next-joins" => &self.land_joins,
					"break-next-registrations" => &self.break_registrations,
					"refuse-next-leaves" => &self.refuse_leaves,
					_ => &self.forget_leaves,
				}
				.set(count.as_i64().unwrap().try_into().unwrap());
				Ok(Argument::Void)
			}
			"last-registered" => Ok(self.registered.borrow().clone().into()),
			// The seat ends without the member's leave, so the room tells
			// the member's next leave that no seat is held.
			"ask-out" | "end-room" => {
				assert!(input.args.is_empty(), "the seat's end carries nothing");
				self.seat_gone.set(Some(if input.verb == "ask-out" {
					"a moderator asked this member out"
				} else {
					"this room has ended"
				}));
				Ok(Argument::Void)
			}
			// A leave through the entrance gives up the seat the connection
			// holds under the leave's join token. A connection with no seat
			// under that token is told so.
			// A seat the directory took by publication is left there by
			// publication and token, and the directory knows no plain leave.
			"leave" | rooms_application::protocol_data::LEAVE_PUBLICATION if input.payload == b"entrance" => {
				use rooms_application::room::join_token;
				let args: Vec<_> = input.args.iter().map(rooms_glowcap::Value).collect();
				let publication = input.verb == rooms_application::protocol_data::LEAVE_PUBLICATION;
				if publication != self.by_publication.get() {
					return Err(loam::refusal(format!("unknown directory method {}", input.verb)));
				}
				let join = if publication {
					join_token::publication_leave(&args)
						.filter(|(named, _)| *named == "exact-publication")
						.map(|(_, join)| join)
						.ok_or_else(|| loam::refusal(join_token::LEAVE_PUBLICATION_SHAPE))?
				} else {
					join_token::entrance_leave(&args).ok_or_else(|| loam::refusal(join_token::LEAVE_SHAPE))?
				};
				if let Some(refused) = self.refused_leave() {
					return Err(refused);
				}
				self.entrance_leaves.set(self.entrance_leaves.get() + 1);
				let mut seated = self.seated.borrow_mut();
				if seated.as_deref() != Some(join.as_str()) {
					return Err(loam::refusal(
						rooms_application::failure::FailureCode::NotRoomMember.line("no seat in this room"),
					));
				}
				*seated = None;
				self.unseen_seats.set(self.unseen_seats.get().saturating_sub(1));
				Ok(Argument::Void)
			}
			"unseen-seats" => Ok((self.unseen_seats.get() as i64).into()),
			"seat-gone" => Ok(Argument::Boolean(self.seat_gone.get().is_some())),
			"seated" => Ok(i64::from(self.seated.borrow().is_some()).into()),
			"entrance-leaves" => Ok((self.entrance_leaves.get() as i64).into()),
			"leave" => {
				assert_eq!(
					input.payload,
					if self.options == 7 { b"name" } else { b"seat" },
					"retirement must select the exact returned lifetime"
				);
				assert!(input.args.is_empty(), "retirement carries no substitute authority");
				if let Some(gone) = self.seat_gone.take() {
					return Err(loam::refusal(
						rooms_application::failure::FailureCode::NotRoomMember.line(gone),
					));
				}
				if let Some(refused) = self.refused_leave() {
					return Err(refused);
				}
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
			"subscribe" | "subscribePublication" => {
				assert_eq!(
					input.payload, b"entrance",
					"replacement entrance cannot redirect admitted work"
				);
				let by_publication = input.verb == "subscribePublication";
				let subscription = if by_publication {
					let [publication, subscription @ ..] = input.args else {
						panic!("a publication join names its publication")
					};
					assert_eq!(publication.as_str(), Some("exact-publication"));
					subscription
				} else {
					input.args
				};
				let [nick, inbox, join] = subscription else {
					panic!("exact subscription inputs")
				};
				self.by_publication.set(by_publication);
				let join = rooms_application::room::join_token::JoinToken::new(join.as_str().unwrap())
					.expect("the join carries its token");
				assert!(nick.as_str().is_some_and(rooms_application::room::inbox::valid_nick));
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
				if let Some(left) = self.land_joins.get().checked_sub(1) {
					self.land_joins.set(left);
					self.unseen_seats.set(1);
					*self.seated.borrow_mut() = Some(join.as_str().into());
					return Ok(Argument::Void);
				}
				self.unseen_seats.set(0);
				*self.seated.borrow_mut() = Some(join.as_str().into());
				Ok(Argument::List(vec![
					call.disclose(0, false)?,
					"participant".into(),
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
				]))
			}
			"register" => {
				assert_eq!(input.payload, b"entrance");
				let [nick, locator, Argument::Reference(inbox), allocation] = input.args else {
					panic!("exact registration inputs")
				};
				let nick = nick.as_str().unwrap();
				assert!(rooms_application::room::inbox::valid_nick(nick));
				assert_eq!(locator.as_str(), Some("ocapn://member.id"));
				assert_eq!(allocation.as_str(), Some("exact"));
				// Registering again replaces the registered inbox.
				if input.field_count <= REGISTERED_INBOX {
					call.append_reference(inbox)?;
				} else {
					call.replace_reference(REGISTERED_INBOX, inbox)?;
				}
				self.joins.set(self.joins.get() + 1);
				let broken = [&self.break_joins, &self.break_registrations]
					.into_iter()
					.find(|count| count.get() > 0);
				if let Some(count) = broken {
					count.set(count.get() - 1);
					return Err(loam::refusal("upstream registration has an unknown outcome"));
				}
				*self.registered.borrow_mut() = nick.into();
				Ok(Argument::List(vec![
					nick.into(),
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
			"land-next-joins",
			"break-next-registrations",
			"refuse-next-leaves",
			"forget-next-leaves",
			"last-registered",
			"unseen-seats",
			"seated",
			"entrance-leaves",
			"ask-out",
			"end-room",
			"seat-gone",
			"break-next-profile",
			"profile-refusals",
		]
		.into_iter()
		.map(|verb| Method {
			verb: verb.into(),
			retry: Retry::ReadOnly,
		})
		.chain(core::iter::once(Method {
			verb: "leave".into(),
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
			land_joins: Cell::new(0),
			unseen_seats: Cell::new(0),
			seated: Default::default(),
			entrance_leaves: Cell::new(0),
			break_registrations: Cell::new(0),
			refuse_leaves: Cell::new(0),
			forget_leaves: Cell::new(0),
			by_publication: Cell::new(false),
			seat_gone: Cell::new(None),
			registered: Default::default(),
			break_profile: Cell::new(false),
			profile_refusals: Cell::new(0),
		}),
	}
}
