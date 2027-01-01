//! One command admission stages its original source, intent and exact targets.
use super::super::{
	State,
	executor::Seat,
	records::{self, Field, References},
};
use super::{dispatch, page_of, refuse, values};
use glowcap::{
	Argument, Ref, Result,
	loam::{self, Call, Invocation},
};
use rooms_application::{
	content::session::{
		custody::{self, FieldKey, Held, Outcome},
		effects, local, workspace,
	},
	failure::FailureCode,
	fields::{List, Text},
	room::message::LineId,
	session::command::{Command, Effect, Request, Route},
};
use rooms_glowcap::client::{Deadline, Tasks};
use std::{num::NonZeroU64, rc::Rc};

/// A remote member can see a join before the worker has adopted its returned
/// seat, or while a seat that cannot post is being replaced. Only the exact
/// worker's held admission for the join under way can make such a post wait. An arbitrary held receipt,
/// another conversation, or a failed membership cannot.
pub(super) fn acquiring_post_seat<P: Tasks + Deadline + Clone + 'static, R: custody::References>(
	owner: &State<P>,
	request: &Request<'_, impl rooms_application::room::ArgumentView>,
	intent: &workspace::Intent,
	receipts: &custody::EffectReceipts<R>,
) -> bool {
	if request.route() != Route::Effect(Effect::Say) {
		return false;
	}
	let Some(room) = request.args().next().and_then(|id| intent.room(id)) else {
		return false;
	};
	if room.posts() || !room.requests_membership() {
		return false;
	}
	let (Some(inbox), Some(entrance)) = (room.entering, room.entrance()) else {
		return false;
	};
	receipts.as_slice().iter().any(|receipt| {
		let [target, custody::RetainedField::RoomInbox(callback)] = receipt.targets.as_slice() else {
			return false;
		};
		target.borrowed().coordinate() == entrance
			&& callback.key == inbox
			&& receipt.disposition == custody::Disposition::Held
			&& matches!(receipt.outcome, Outcome::Unresolved | Outcome::Committed { .. })
			&& receipt
				.operation
				.text()
				.as_str()
				.is_some_and(|id| owner.memberships.acquiring(id))
	})
}

pub(super) fn admit<P: Tasks + Deadline + Clone + 'static>(
	owner: &Rc<State<P>>,
	call: &mut Call<'_>,
	input: Invocation<'_>,
	mut record: records::Record,
) -> Result<Argument> {
	let declared = values(input.args);
	let request = Request::parse(&declared).map_err(|error| loam::refusal(error.to_string()))?;
	let operation = Text::new(request.id().into()).ok_or_else(|| refuse("invalid operation id"))?;
	let canonical = request.canonical().map_err(|_| refuse("invalid command intent"))?;
	let intent = Text::new(canonical.clone().into()).ok_or_else(|| refuse("effect intent exceeds receipt capacity"))?;
	if !record.fence.admits(request.base(), input.content_revision) {
		// This reply proves absence of admission: no receipt, continuation or
		// upstream effect was installed. Callers may prepare a new gesture only
		// after comparing its original selection with the current workspace.
		return Ok("conflict".into());
	}
	// The allowance bounds the work every request costs the session, so a
	// request refused below, `receipts-full` included, still spends it. The
	// charge is in memory and the Loam rollback of a refused callback leaves
	// it spent.
	owner
		.admission
		.borrow_mut()
		.command(call, &request, owner.platform.monotonic_millis())
		.map_err(super::super::admission::callback_error)?;
	if local::recognizes(request.route()) {
		let retention = request.route() == Route::Workspace(Command::ChooseHistoryRetention);
		if retention && record.intent.history_erasure.is_some() {
			return Err(refuse(
				"history erasure is still pending; recover its original operation",
			));
		}
		local::apply(&request, &mut record.intent, &mut record.custody).map_err(|refusal| {
			refuse(&match refusal {
				local::Refusal::DirectOpen => workspace::InvalidIntent::DirectOpen.to_string(),
				local::Refusal::ThreadDraftsFull => rooms_application::failure::FailureCode::ThreadDraftsFull
					.line("a room keeps a draft for each thread it can hold open"),
				_ => "invalid workspace gesture".to_owned(),
			})
		})?;
		if request.route() == Route::Workspace(Command::CloseDirect)
			&& let Some(id) = request.args().next()
		{
			super::super::continuation::close_conversation(&mut record, id);
		}
		let erasing = retention && !record.intent.keep_history;
		if erasing && owner.recording.borrow().is_none() {
			return Err(refuse("session recording owner is not installed"));
		}
		if erasing {
			record.intent.history_erasure = Some(operation.clone());
		}
		let source = call.source()?;
		reserve(
			owner,
			&mut record,
			receipt(input, operation.clone(), intent.clone(), source.clone(), Vec::new())?,
		)?;
		if !erasing {
			effects::settle(
				&mut record.effects,
				&operation,
				&Field::Held(source),
				&intent,
				Outcome::Committed {
					result: Text::new("null".into())
						.ok_or_else(|| refuse("local acknowledgment text is not admitted"))?,
					retained: List::default(),
				},
			)
			.map_err(|_| refuse("workspace receipt settlement differs"))?;
		}
		records::replace(call, input, &mut record)?;
		return Ok(if erasing { "pending" } else { "committed" }.into());
	}
	if super::super::archive_sharing::recognizes(request.route()) {
		return super::super::archive_sharing::admit(owner, call, input, record, &request);
	}
	if super::super::manager_recovery::recognizes(request.route()) {
		return super::super::manager_recovery::admit(owner, call, input, record, &request);
	}
	let mut dispatch = dispatch(input.args)?;
	if let Some((room, seat)) = dispatch.profile_seat()
		&& !owner
			.memberships
			.supports_profile(room, seat, &record.intent, &call.source()?)
	{
		return Err(refuse(
			"the selected participant seat has not advertised member profiles",
		));
	}
	let retiring_membership = dispatch.retires_membership();
	let retiring_publication = dispatch.retires_publication();
	let dependent_argument = dispatch.dependent_argument();
	let argument_position = dispatch.argument_position();
	let revocation = dispatch.revokes_selected();
	let offer = dispatch.offers_selected();
	let coordinates = dispatch.targets(&record.intent).map_err(|_| {
		if acquiring_post_seat(owner, &request, &record.intent, &record.effects) {
			crate::session::fault::room_post_waited();
			return refuse(&FailureCode::RoomJoining.line("the session is acquiring this room's seat"));
		}
		refuse("effect target is not selected in this workspace")
	})?;
	// A direct line states the number its author keeps it under, so the
	// receiver and this session's own record call it by one.
	let number = if dispatch.carried().is_some() && coordinates[0].role == custody::Role::DirectAccess {
		let id = super::super::outgoing::next_id(owner, &record)?;
		let line = LineId::new(id.get()).ok_or_else(|| refuse("line identities exhausted"))?;
		dispatch.numbered(line);
		Some(id)
	} else {
		None
	};
	// A direct line returns no notice of itself, so the session keeps what it carries.
	let carried = dispatch
		.carried()
		.filter(|_| coordinates[0].role == custody::Role::DirectAccess)
		.cloned();
	let (_, mut mutation) = dispatch
		.bind(&record.intent)
		.map_err(|_| refuse("effect target is not selected in this workspace"))?;
	let targets = coordinates
		.iter()
		.map(|coordinate| {
			let target = record
				.custody
				.get(*coordinate)
				.ok_or_else(|| refuse("effect target custody is absent"))?;
			records::reference(&target).resolve(call, input)
		})
		.collect::<Result<Vec<_>>>()?;
	let mut runtime_targets = targets.clone();
	if dependent_argument {
		let coordinate = coordinates
			.get(1)
			.ok_or_else(|| refuse("callback target is not declared"))?;
		let target = record
			.custody
			.get(*coordinate)
			.ok_or_else(|| refuse("callback custody is absent"))?;
		let Field::Retained(location) = records::reference(&target) else {
			return Err(refuse("callback must be selected from retained custody"));
		};
		let page = page_of(input, *location, "invalid callback page")?;
		runtime_targets[1] = Ref::try_from(&call.disclose_page(page, location.field, true)?)
			.map_err(|_| refuse("callback capability required"))?;
	}
	let recipe = if revocation || offer.is_some() {
		let coordinate = *coordinates
			.get(1)
			.ok_or_else(|| refuse("selected authority is not declared"))?;
		saved_recipe(call, input, &record, coordinate)?
	} else {
		None
	};
	// A saved room recipe crosses as text the invitee saves, so the room
	// outlasts both sessions and the continuation copies no reference for it.
	// A room held only live crosses as the exact reference.
	let offered = offer.zip(recipe.as_ref());
	if let Some((verb, _)) = offered {
		mutation.verb = verb.into();
		runtime_targets.truncate(1);
	}
	let seat = Seat::reserve(owner, request.id(), record.effects.as_slice())?;
	// Disclosure lends callback custody only through this call. The
	// continuation owns the facet before any commit or worker wait.
	let (reservation, pending) = call.reserve_continuation_copying(&runtime_targets)?;
	let mut args = Vec::with_capacity(mutation.args.len() + usize::from(coordinates.len() > 1));
	args.extend(mutation.args.into_iter().map(rooms_glowcap::effect_argument));
	if revocation {
		let uri = recipe
			.as_deref()
			.ok_or_else(|| refuse("selected authority has no publication recipe"))?;
		let token = rooms_glowcap::routes::authority_token(uri)
			.map_err(|error| *error)?
			.ok_or_else(|| refuse("selected authority has no publication identity"))?;
		args.push(token.into());
	} else if let Some((_, uri)) = offered {
		args.push(uri.as_str().into());
	} else if coordinates.len() > 1 {
		let index = argument_position.unwrap_or(args.len());
		args.insert(index, Argument::Reference(reservation.target(1)?));
	}
	let source = reservation.source()?;
	let mut made_room = false;
	let outgoing = if let (Some(carried), Some(id)) = (carried, number) {
		made_room = rooms_application::content::session::outgoing::make_room(&mut record, 0);
		let arguments: Vec<_> = request.args().collect();
		let conversation = arguments[0];
		let text = arguments[1];
		Some(super::super::outgoing::Capture::post(
			owner,
			&mut record,
			input,
			call,
			source.clone(),
			super::super::outgoing::Post {
				id,
				operation: request.id(),
				conversation,
				text,
				carried,
				files: &[],
			},
		)?)
	} else if coordinates[0].role == custody::Role::Line {
		let change = if mutation.verb == rooms_application::protocol_data::WITHDRAW {
			rooms_application::room::message::ChangeKind::Withdrawn
		} else {
			rooms_application::room::message::ChangeKind::Edited
		};
		super::super::outgoing::Capture::change(
			owner,
			&mut record,
			call,
			input,
			coordinates[0],
			super::super::outgoing::Edit {
				text: args.first().and_then(Argument::as_str).unwrap_or(""),
				change,
				keep: None,
				submitted: &[],
			},
		)?
	} else {
		None
	};
	if retiring_membership {
		let coordinate = coordinates[0];
		local::retire_membership(&mut record.intent, &mut record.custody, coordinate.key.retag())
			.map_err(|_| refuse("selected membership has changed"))?;
	}
	if retiring_publication {
		let coordinate = coordinates[0];
		local::retire_publication(&mut record.intent, &mut record.custody, coordinate.key.retag())
			.map_err(|_| refuse("selected publication has changed"))?;
	}
	let retained = coordinates
		.into_iter()
		.enumerate()
		.map(|(index, coordinate)| {
			// Receipts save the original checked fields. The runtime
			// callback facet is derived once from those exact inputs.
			records::restored(coordinate, Field::Held(targets[index].clone()))
		})
		.collect();
	let mut admitted = receipt(input, operation, intent, source.clone(), retained)?;
	if request.name() == "startDirect" {
		let mut args = request.args();
		let id = args.next().ok_or_else(|| refuse("directory argument is absent"))?;
		let registration = args
			.nth(1)
			.ok_or_else(|| refuse("peer registration argument is absent"))?;
		let opening = args.next().ok_or_else(|| refuse("opening argument is absent"))?;
		let directory = record
			.intent
			.directories
			.as_slice()
			.iter()
			.find(|row| row.id.text().as_str() == Some(id))
			.ok_or_else(|| refuse("selected directory is absent"))?;
		if let (Some(name), Some(callback)) = (directory.name, directory.inbox) {
			admitted.introduction = Some(rooms_application::content::session::workspace::Introduction {
				access: directory.access,
				name,
				callback,
				registration: Text::new(registration.into())
					.ok_or_else(|| refuse("peer registration is not admitted"))?,
				nick: directory.nickname().clone(),
				opening: Text::new(opening.into()).ok_or_else(|| refuse("opening is not admitted"))?,
			});
		}
	}
	admitted.outgoing = outgoing.as_ref().map(super::super::outgoing::Capture::reservation);
	reserve(owner, &mut record, admitted)?;
	if retiring_membership || retiring_publication || made_room {
		records::replace(call, input, &mut record)?;
	} else {
		records::replace_effects(call, input, &record)?;
	}
	seat.start(
		pending,
		source,
		canonical,
		super::super::executor::CallIntent {
			reply: mutation.reply,
			verb: mutation.verb,
			args,
		},
		outgoing,
	)?;
	Ok(Argument::String("pending".into()))
}
/// The selected target's canonical foreign recipe, copied out of the
/// restoration its preparation requested with a URI so the call stays free
/// to reserve its continuation. Live custody and local recipes answer None.
fn saved_recipe(
	call: &Call<'_>,
	input: Invocation<'_>,
	record: &records::Record,
	coordinate: custody::Coordinate,
) -> Result<Option<String>> {
	let field = record
		.custody
		.get(coordinate)
		.ok_or_else(|| refuse("selected authority custody is absent"))?;
	let Field::Retained(location) = records::reference(&field) else {
		return Ok(None);
	};
	let page = page_of(input, *location, "invalid selected authority page")?;
	Ok(call.page_saved_uri(page, location.field)?.map(str::to_owned))
}
pub(in crate::session::managed) fn receipt(
	input: Invocation<'_>,
	operation: rooms_application::session::state::OperationId,
	canonical_intent: Text<262144, true>,
	source: Ref,
	targets: Vec<custody::RetainedField<References>>,
) -> Result<custody::EffectReceipt<References>> {
	let generation =
		NonZeroU64::new(input.bound_resource.id.generation).ok_or_else(|| refuse("invalid resource incarnation"))?;
	Ok(custody::EffectReceipt {
		operation,
		disposition: custody::Disposition::Held,
		outgoing: None,
		introduction: None,
		canonical_intent,
		resource_generation: generation,
		source: Held {
			key: FieldKey::new(NonZeroU64::MIN, generation),
			reference: Field::Held(source),
		},
		targets: List::new(targets).ok_or_else(|| refuse("too many declared effect targets"))?,
		outcome: Outcome::Unresolved,
	})
}
pub(in crate::session::managed) fn reserve<P: Tasks + Deadline + Clone + 'static>(
	owner: &Rc<State<P>>,
	record: &mut records::Record,
	receipt: custody::EffectReceipt<References>,
) -> Result<()> {
	// A paused job whose receipt is settled pins that receipt for nothing, so
	// it is retired before the window looks for a receipt to evict.
	super::super::executor::retire_ended(owner, record.effects.as_slice());
	let left = effects::reserve(&mut record.effects, receipt, |operation| {
		// Jobs are keyed by text, so an operation without scalar text has none.
		operation
			.text()
			.as_str()
			.is_some_and(|id| owner.jobs.borrow().contains_key(id))
	})
	.map_err(|refusal| match refusal {
		effects::Refusal::Capacity => loam::refusal(
			rooms_application::failure::FailureCode::ReceiptsFull
				.line("every receipt place holds an unfinished request"),
		),
		effects::Refusal::Source | effects::Refusal::Intent => refuse("effect witness or intent differs"),
		effects::Refusal::Unresolved => refuse("effect receipt is already held"),
		effects::Refusal::Settled => refuse("a new effect receipt must be unresolved"),
		effects::Refusal::Unknown => refuse("unknown effect"),
	})?;
	// A sender inside the session that waits on the receipt that left reads
	// how it settled from the answer recorded here.
	if let Some(left) = left
		&& let Some(id) = left.operation.text().as_str()
		&& owner.awaited.contains(id)
	{
		// tolerant: a receipt whose text cannot be answered leaves its sender
		// reading `unknown effect`, as it would with no record, and never
		// refuses the command that made room.
		if let Ok(answer) = super::receipts::left(&left) {
			owner.awaited.record(id, answer);
		}
	}
	Ok(())
}
