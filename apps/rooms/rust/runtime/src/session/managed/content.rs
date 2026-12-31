//! Shared admission owns policy. This callback owns workspace and receipt data.
mod acquisition;
mod activity;
mod archive_connection;
mod authority;
pub(super) mod commands;
pub(super) mod connection;
mod continuing;
mod grammar;
mod host_registrations;
mod references;
use grammar::{canonical, command_requirement, dispatch, operation, original};
pub(super) use grammar::{original_text, values};
use receipts::{
	ReleaseRequest, authenticate, effect_requirement, location, release_receipt, restore_source, status, text_of,
};
pub(super) mod receipt_observation;
pub(super) mod receipts;
mod registration;
#[cfg(not(target_arch = "wasm32"))]
pub(super) use registration::inspection;
pub(super) use registration::registration;
pub(super) mod direct_thread;
mod discovery;
mod forwarding;
mod imports;
mod inbox;
mod inert;
mod introduction;
mod lifecycle;
mod listed_room;
mod live;
mod membership_retry;
mod outgoing_line;
mod presence;
pub(super) mod reads;
pub(super) mod recording;
mod retention;
mod signaling;
mod snapshot;
use super::{
	State, bridge,
	records::{self, Field, References},
	results, uploads,
};
pub(super) use commands::{receipt, reserve};
use glowcap::{
	Argument, Ref, Result,
	loam::{
		self, Call, Content, Graph, Invocation, Method, PageSchema, ReferenceRequest, Registration, Requirement, Retry,
	},
};
use rooms_application::{
	content::{
		permissions::Permission,
		session::{
			self,
			custody::{self, Outcome},
			dispatch::Dispatch,
			effects, local, requirements, workspace,
		},
	},
	fields::{List, Text},
	session::command::Request,
};
use rooms_glowcap::{
	Value,
	client::{Deadline, Tasks},
};
use std::rc::Weak;

struct SessionContent<P: Tasks + Deadline + Clone + 'static>(Weak<State<P>>);
/// The page of the call's graph that retained custody at `held` names, or the
/// refusal that says `what` names an invalid page.
pub(super) fn page_of<'a>(input: Invocation<'a>, held: records::Location, what: &str) -> Result<loam::Page<'a>> {
	input
		.graph
		.and_then(|pages| pages.get(held.page.checked_sub(1)?))
		.ok_or_else(|| refuse(what))
}

pub(super) fn refuse(message: &str) -> glowcap::Error {
	loam::refusal(message)
}
/// The refusal for a workspace replacement `Intent::replace_configuration`
/// turned down. Its code tells the caller that nothing was saved.
pub(super) fn refuse_configuration(invalid: workspace::InvalidIntent) -> glowcap::Error {
	refuse(&rooms_application::failure::FailureCode::WorkspaceRefused.line(invalid))
}
pub(super) fn text(value: &Argument) -> Result<&str> {
	value.as_str().ok_or_else(|| refuse("session text argument required"))
}
pub(super) use records::Reading as MetadataRecord;
impl<P: Tasks + Deadline + Clone + 'static> SessionContent<P> {
	fn declared_requirement(&self, input: Invocation<'_>) -> Result<Requirement> {
		let owner = self.owner(input.verb)?;
		let private = continuing::private(input);
		let input = continuing::input(self, input)?;
		// Forwarding bypasses invoke; application lifetime belongs to admission
		// too, including the fresh source check after every upstream wait.
		if matches!(
			input.verb,
			"restore-custody" | "settle-history-erasure" | "retention-intent"
		) {
			super::retained::authorize(input, &owner.writer.root()?)?;
		}
		use Permission::*;
		match input.verb {
			super::continuation::VERB => super::continuation::requirement(input, &owner.writer.root()?),
			rooms_glowcap::client::direct::continuation::RECOVERY_READER => super::recovery_reader::requirement(input),
			super::recovery_access::GRANT => super::recovery_access::requirement(input, &owner.writer.root()?),
			"retire-room-authority" => authority::requirement(input, &owner.writer.root()?),
			"inert-effects" | "release-inert-effect" => inert::requirement(input, &owner.writer.root()?),
			"observe-direct-connection" => connection::requirement(input, &owner.writer.root()?),
			"observe-archive-connection" => archive_connection::requirement(input, &owner.writer.root()?),
			verb if direct_thread::handles(verb) => direct_thread::requirement(input, &owner.writer.root()?),
			"record-inbox" => {
				recording::authorize(input, &owner.writer.root()?)?;
				inbox::selection(recording::callback(input)?)?;
				Requirement::new(&[ObserveWorkspace.key()], &[])
			}
			"workspace-history-reader" => {
				let (device, files) = reads::history_source(input.args)?;
				let keys = [if device { History.key() } else { ReadArchive.key() }, ReadFile.key()];
				Requirement::new(&keys[..if files { 2 } else { 1 }], &[])
			}
			"activity-recipe" | "retain-incoming" | "acquire-activity" if private => {
				activity::room_invitation_requirement(&owner, input)
			}
			"activity-reader" | "activity-file" | "activity-recipe" | "retain-incoming" | "acquire-activity" => {
				activity::requirement(input)
			}
			"typing-sender" | "thread-publisher" => presence::requirement(input),
			rooms_glowcap::live::HOSTING | rooms_glowcap::live::FOLLOWING | rooms_glowcap::live::CALLING => {
				live::requirement(input)
			}
			"signaling-route" => signaling::requirement(input),
			"signaling-selected" => signaling::selected_requirement(input),
			"directory-reader" => discovery::requirement(input),
			"resynchronize-discovery" => {
				if !input.args.is_empty() {
					return Err(refuse("discovery resynchronization takes no arguments"));
				}
				Requirement::new(&[ObserveWorkspace.key()], &[])
			}
			"retry-membership" => membership_retry::requirement(input),
			"check-discovery" | "discovery-selected" => discovery::admission_requirement(input),
			"archive-reader"
			| "history-reader"
			| "bridge-form-reader"
			| "room-members-reader"
			| "room-author-reader"
			| "file-reader"
			| "custody-recipe"
			| "direct-route"
			| "export-configuration"
			| "archive-issuer-reader"
			| "operations-reader"
			| "trace-snapshot"
			| reads::ARRIVES_BESIDE
			| "room-identity-reader" => reads::requirement(input),
			"sendFiles" | "refileLine" => {
				uploads::Request::read(input.verb, input.args)?;
				Requirement::new(&[InteractWorkspace.key()], &[])
			}
			"submit-bridge" => {
				bridge::request(input.args)?;
				Requirement::new(&[InteractWorkspace.key()], &[])
			}
			"bridge-reapplication" => Requirement::new(&[InteractWorkspace.key()], &[]),
			"forget-bridge" => Requirement::new(&[InteractWorkspace.key(), ManageCustody.key()], &[]),
			"command" => command_requirement(input.args, &[]),
			"effect-result" => {
				let [_, intent] = input.args else {
					return Err(refuse("effect-result takes id and original intent"));
				};
				effect_requirement(intent, &[])
			}
			"effect-status" | "effect-intent" | "effect-holder" | "effect-adopted" | "resume-effect"
			| "release-effect" | "effect-inventory" | "held-effects" => receipts::requirement(input),
			"import-result" | "acquire-result-workspace" | "acquire-created-room" => {
				let request = imports::Request::parse(input.verb, input.args)?;
				let additional: &[Permission] =
					if input.verb == "acquire-result-workspace" && request.participation(input)? {
						&[]
					} else if input.verb != "import-result" {
						&[ManageCustody, ReplaceWorkspace]
					} else {
						&[ManageCustody]
					};
				effect_requirement(request.intent, additional)
			}
			"effect-reader" => {
				let [_, intent] = input.args else {
					return Err(refuse("effect-reader takes operation id and original intent"));
				};
				effect_requirement(intent, &[])
			}
			"snapshot" | "addressed-snapshot" => {
				snapshot::requirement(input)?;
				Requirement::new(&[ObserveWorkspace.key()], &[])
			}
			"resource-key" | "bridge-witnesses" => Requirement::new(&[ObserveWorkspace.key()], &[]),
			"check-inbox" => {
				inbox::selection(input)?;
				Requirement::new(&[ObserveWorkspace.key()], &[])
			}
			"check-outgoing-line" => {
				outgoing_line::selection(input)?;
				Requirement::new(&[ObserveWorkspace.key()], &[])
			}
			"accept-direct-introduction" | "adopt-direct-route" => Requirement::new(&[InteractWorkspace.key()], &[]),
			"restore-custody" | "settle-history-erasure" | "retention-intent" => {
				Requirement::new(&[ManageCustody.key()], &[])
			}
			"room-membership-reader" | "room-membership-ready" | "join-listed-room" => {
				Requirement::new(&[ObserveWorkspace.key(), InteractWorkspace.key()], &[])
			}
			"replaceWorkspace" => Requirement::new(&[ReplaceWorkspace.key()], &[]),
			"release" => Requirement::new(&[ManageCustody.key(), ReplaceWorkspace.key()], &[]),
			"acquire-workspace" if private => continuing::acquisition_requirement(),
			"acquire-workspace" => Requirement::new(&[ManageCustody.key(), ReplaceWorkspace.key()], &[]),
			"import" | "initialize" | "retire-host-registrations" | "settle-effect" | receipts::SETTLEMENT_STATUS => {
				Requirement::new(&[ManageCustody.key()], &[])
			}
			_ => Err(refuse("unknown session method")),
		}
	}
}
impl<P: Tasks + Deadline + Clone + 'static> Content for SessionContent<P> {
	fn forward_admission(&self) -> Option<&dyn loam::ForwardAdmission> {
		Some(self)
	}
	fn dependent_requirement(&self, input: Invocation<'_>) -> Result<Requirement> {
		let _owner = self.owner(input.verb)?;
		use rooms_application::protocol_data as protocol;
		match input.verb {
			rooms_application::directory::registration::VOUCHER => {
				Requirement::new(&[Permission::InteractWorkspace.key()], &[])
			}
			"addLease" | "removeLease" | "closeConnection" => Requirement::new(
				&[Permission::InteractWorkspace.key(), Permission::UseOperations.key()],
				&[],
			),
			rooms_application::direct::standing::READ => Requirement::new(&[Permission::ObserveWorkspace.key()], &[]),
			rooms_application::room::membership::SUBSCRIBE => {
				Requirement::new(&[Permission::InteractWorkspace.key()], &[])
			}
			verb if rooms_application::room::post::posts(verb) => {
				Requirement::new(&[Permission::InteractWorkspace.key()], &[])
			}
			protocol::EDIT
			| protocol::ATTACH
			| rooms_application::room::receipt::ATTACH
			| protocol::REFILE
			| protocol::WRITE
			| protocol::DISCARD
			| rooms_application::direct::DM
			| rooms_application::direct::READY
			| rooms_application::direct::HAND_ROOM
			| rooms_application::direct::OFFER_ROOM
			| rooms_application::direct::HAND_ARCHIVE
			| rooms_application::direct::OFFER_ARCHIVE
			| rooms_glowcap::client::direct::continuation::OFFER
			| rooms_glowcap::client::direct::continuation::RECOVER
			| rooms_glowcap::client::direct::continuation::REDEEM
			| rooms_glowcap::client::direct::continuation::VERIFY
			| rooms_glowcap::client::direct::continuation::RETIRE
			| protocol::WITHDRAW
			| protocol::TYPING
			| rooms_application::room::threads::PUBLISH
			| rooms_application::signaling::OFFER_INBOX
			| rooms_application::signaling::OFFER
			| rooms_application::signaling::ANSWER
			| rooms_application::signaling::CANDIDATE
			| rooms_application::signaling::DONE
			| rooms_application::signaling::DECLINE
			| rooms_application::signaling::CHECK
			| protocol::AWAY
			| protocol::LEAVE
			| protocol::STEP_OUT
			| protocol::REVOKE
			| rooms_application::bridge::SUBMIT
			| protocol::PUBLICATION_READY
			| protocol::SET_SUBJECT => Requirement::new(&[Permission::InteractWorkspace.key()], &[]),
			protocol::SET_PROFILE => {
				let [kind, _] = input.args else {
					return Err(refuse("setProfile takes a kind and a description"));
				};
				let kind = rooms_application::room::profile::MemberKind::parse(text(kind)?)
					.ok_or_else(|| refuse("unknown member kind"))?;
				Requirement::new(&[requirements::room_profile(kind).key()], &[])
			}
			protocol::READ => Requirement::new(&[Permission::ReadFile.key()], &[]),
			// A received history opens its files through the same reader.
			rooms_application::archive::blobs::admission::ATTACHMENT
			| rooms_application::archive::blobs::admission::BLOB => {
				Requirement::new(&[Permission::ReadArchive.key(), Permission::ReadFile.key()], &[])
			}
			rooms_application::archive::protocol::NARROW => Requirement::new(&[Permission::ReadArchive.key()], &[]),
			protocol::PUBLICATION_DESCRIBE => Requirement::new(&[Permission::UseOperations.key()], &[]),
			protocol::HISTORY => Requirement::new(&[Permission::History.key()], &[]),
			// The answers the room identity reader discloses. Its facade forwards
			// to the seat or the live way in this session holds.
			protocol::MANAGED_ROOM_IDENTITY | protocol::ROOM_IDENTITY | protocol::MEMBERSHIP_KIND => Requirement::new(
				&[Permission::ManageCustody.key(), Permission::ReplaceWorkspace.key()],
				&[],
			),
			"room-membership-ready" => Requirement::new(
				&[Permission::ObserveWorkspace.key(), Permission::InteractWorkspace.key()],
				&[],
			),
			protocol::NOTIFY
			| protocol::ROOM_MEMBERS
			| rooms_application::room::threads::PUBLICATIONS
			| rooms_application::room::author::READ
			| rooms_application::server::rooms::author_presence::READ
			| rooms_application::bridge::ASK => Requirement::new(&[Permission::ObserveWorkspace.key()], &[]),
			_ => Err(refuse("unknown dependent session method")),
		}
	}
	fn requirement(&self, input: Invocation<'_>) -> Result<Requirement> {
		let verb = input.verb;
		self.declared_requirement(input)
			.inspect_err(|error| self.report_refusal(verb, error))
	}
	fn references(&self, input: Invocation<'_>) -> Result<Vec<ReferenceRequest>> {
		let verb = input.verb;
		self.reference_requests(input)
			.inspect_err(|error| self.report_refusal(verb, error))
	}
	fn invoke(&self, call: &mut Call<'_>, input: Invocation<'_>) -> Result<Argument> {
		let owner = self.owner(input.verb)?;
		if let Some(class) = super::admission::invocation_class(input.verb) {
			owner
				.admission
				.borrow_mut()
				.work(call, class, None, owner.platform.monotonic_millis())
				.map_err(super::admission::callback_error)?;
		}
		let private = continuing::private(input);
		let private_args = input.args;
		let input = continuing::input(self, input)?;
		if input.verb == super::continuation::VERB {
			return super::continuation::invoke(call, input, &owner.writer, || {
				(owner.wall_clock)(&owner.platform).map_err(|_| refuse("direct continuation clock unavailable"))
			});
		}
		if input.verb == rooms_glowcap::client::direct::continuation::RECOVERY_READER {
			return super::recovery_reader::open(&owner, call, input);
		}
		if input.verb == super::recovery_access::GRANT {
			return super::recovery_access::invoke(call, input, &owner.writer.root()?);
		}
		if input.verb == "retire-host-registrations" {
			return host_registrations::invoke(call, input, &owner.writer.root()?);
		}
		if input.verb == "effect-reader" {
			return receipt_observation::reader(&owner, call, input);
		}
		if direct_thread::handles(input.verb) {
			return direct_thread::invoke(&owner, call, input);
		}
		if input.verb == "record-inbox" {
			return recording::invoke(call, input, &owner.writer.root()?);
		}
		if input.verb == "retire-room-authority" {
			return authority::invoke(call, input, &owner.writer.root()?);
		}
		if matches!(input.verb, "retention-intent" | "settle-history-erasure") {
			return retention::invoke(call, input, &owner.writer.root()?);
		}
		if input.verb == "workspace-history-reader" {
			let recording = owner.recording.borrow();
			return reads::selected_history(call, input, recording.as_ref().map(|sink| sink.reader()));
		}
		if input.verb == "observe-archive-connection" {
			return archive_connection::invoke(&owner, call, input);
		}
		if input.verb == "observe-direct-connection" {
			return connection::invoke(&owner, call, input);
		}
		if matches!(
			input.verb,
			"activity-reader" | "activity-file" | "activity-recipe" | "retain-incoming"
		) {
			return activity::invoke(&owner, call, input);
		}
		if input.verb == "acquire-activity" {
			return activity::acquire(&owner, call, input, private.then_some(private_args));
		}
		if matches!(input.verb, "typing-sender" | "thread-publisher") {
			return presence::invoke(call, input);
		}
		if input.verb == rooms_glowcap::live::HOSTING {
			return live::invoke(&owner, call);
		}
		if matches!(
			input.verb,
			rooms_glowcap::live::FOLLOWING | rooms_glowcap::live::CALLING
		) {
			return live::follow(&owner, call, input);
		}
		if input.verb == "signaling-route" {
			return signaling::invoke(call, input);
		}
		if input.verb == "signaling-selected" {
			return signaling::selected(input);
		}
		if input.verb == "directory-reader" {
			return discovery::invoke(call, input);
		}
		if input.verb == "resynchronize-discovery" {
			owner
				.discovery_refresh
				.request()
				.map_err(super::admission::callback_error)?;
			return Ok(Argument::Void);
		}
		if input.verb == "retry-membership" {
			return membership_retry::invoke(&owner.discovery_refresh, input);
		}
		if input.verb == "check-discovery" {
			return discovery::admit(call, input);
		}
		if input.verb == "discovery-selected" {
			return discovery::selected(input);
		}
		if input.verb == "check-inbox" {
			return inbox::invoke(call, input);
		}
		if input.verb == "check-outgoing-line" {
			return outgoing_line::invoke(call, input);
		}
		if matches!(input.verb, "accept-direct-introduction" | "adopt-direct-route") {
			return introduction::invoke(call, input);
		}
		if input.verb == "restore-custody" {
			return super::retained::invoke(call, input, &owner.writer.root()?);
		}
		if matches!(input.verb, "inert-effects" | "release-inert-effect") {
			return inert::invoke(&owner, call, input);
		}
		if input.verb == "initialize" {
			if call.source()? != owner.writer.root()? {
				return Err(refuse("private session root required"));
			}
			if !input.args.is_empty() {
				return Err(refuse("initialize takes no arguments"));
			}
			if input.graph.is_some_and(|pages| !pages.is_empty()) {
				// Startup validates the committed codec without restoring custody
				// or replacing content. Restart cannot erase workspace or receipts.
				records::opened(input)?;
				return Ok(Argument::Void);
			}
			if input.graph.is_none() {
				return Err(refuse("session graph is not prepared"));
			}
			let (intent, fence) = session::records::decode_workspace(&[input.payload])
				.map_err(|_| refuse("invalid initial workspace"))?;
			let mut record = workspace::Record {
				binding: custody::ResourceBinding {
					resource: input.bound_resource,
				},
				intent,
				fence,
				custody: custody::Custody::<References>::default(),
				outgoing: List::default(),
				bridges: Default::default(),
				continuations: Default::default(),
				effects: List::default(),
			};
			records::replace(call, input, &mut record)?;
			return Ok(Argument::Void);
		}
		if matches!(
			input.verb,
			"effect-status"
				| receipts::SETTLEMENT_STATUS
				| "effect-result"
				| "settle-effect"
				| "effect-intent"
				| "effect-holder"
				| "effect-adopted"
				| "resume-effect"
				| "release-effect"
				| "effect-inventory"
				| "held-effects"
		) {
			return self.receipt(call, input, &owner);
		}
		if matches!(
			input.verb,
			"import-result" | "acquire-result-workspace" | "acquire-created-room"
		) {
			return imports::invoke(call, input);
		}
		if matches!(input.verb, "sendFiles" | "refileLine") {
			return uploads::admit(&owner, call, input);
		}
		if input.verb == "submit-bridge" {
			return bridge::admit(&owner, call, input);
		}
		if input.verb == "bridge-reapplication" {
			return bridge::reapplication(call, input);
		}
		if input.verb == "forget-bridge" {
			return bridge::forget(&owner, call, input);
		}
		if matches!(input.verb, "room-membership-reader" | "room-membership-ready") {
			return listed_room::ready(&owner, call, input);
		}
		if input.verb == "join-listed-room" {
			return listed_room::invoke(call, input);
		}
		if matches!(input.verb, "import" | "acquire-workspace") {
			return acquisition::invoke(call, input, private);
		}
		if matches!(
			input.verb,
			"archive-reader"
				| "history-reader"
				| "bridge-form-reader"
				| "room-members-reader"
				| "room-author-reader"
				| "file-reader"
				| "custody-recipe"
				| "direct-route"
				| "export-configuration"
				| "archive-issuer-reader"
				| "operations-reader"
				| "trace-snapshot"
				| reads::ARRIVES_BESIDE
				| "room-identity-reader"
		) {
			if input.verb == "trace-snapshot" {
				return reads::trace_snapshot(input, owner.trace.borrow().as_deref());
			}
			if input.verb == "direct-route" {
				return reads::direct_route(&owner.writer.host, call, input);
			}
			if input.verb == "room-identity-reader" {
				return reads::room_identity(call, input);
			}
			if input.verb == reads::ARRIVES_BESIDE {
				return reads::arrives_beside(&owner.writer.host, call, input);
			}
			return reads::invoke(call, input);
		}
		if input.verb == "bridge-witnesses" {
			if !input.args.is_empty() || call.source()? != owner.writer.root()? {
				return Err(refuse("private session root required for bridge witnesses"));
			}
			let provenance = records::provenance(input)?;
			return super::bridge::credential_snapshot(&input.bound_resource.id.owner, provenance.bridges.as_slice());
		}
		if input.verb == "resource-key" {
			if !input.args.is_empty() {
				return Err(refuse("resource-key takes no arguments"));
			}
			// One fixed 33-byte projection outlives this invocation. Worker
			// startup compares two such replies and retains neither. The key
			// conveys no authority and keeps the private root out of the request.
			return Ok(Argument::Bytes(input.bound_resource.object.to_vec()));
		}
		if matches!(input.verb, "snapshot" | "addressed-snapshot") {
			return snapshot::invoke(call, input);
		}
		if input.verb == "command" {
			let record = records::metadata(input)?;
			let id = operation(&input.args[0])?;
			if record.effects.as_slice().iter().any(|receipt| receipt.operation == id) {
				owner
					.admission
					.borrow_mut()
					.work(
						call,
						rooms_application::admission::Class::Read,
						None,
						owner.platform.monotonic_millis(),
					)
					.map_err(super::admission::callback_error)?;
				let source = call.source()?;
				authenticate(call, input, &record, &id, &source)?;
				let intent = Text::new(canonical(input.args)?.into())
					.ok_or_else(|| refuse("effect intent exceeds receipt capacity"))?;
				let receipt = effects::inspect(&record.effects, &id, &location(&record, &id)?, &intent)
					.map_err(|_| refuse("effect witness or intent differs"))?
					.ok_or_else(|| refuse("effect receipt is not retained"))?;
				return Ok(status(receipt, owner.receipt_running(text(&input.args[0])?, &record)));
			}
		}
		let mut record = records::decode(input)?;
		match input.verb {
			"replaceWorkspace" => {
				let [intent] = input.args else {
					return Err(refuse("replaceWorkspace takes intent"));
				};
				record
					.intent
					.replace_configuration(
						workspace::Intent::decode(text(intent)?).map_err(|_| refuse("invalid workspace intent"))?,
					)
					.map_err(refuse_configuration)?;
				record.intent.validate(&record.custody).map_err(refuse_configuration)?;
				records::replace(call, input, &mut record)?;
				Ok(Argument::Void)
			}
			"release" => {
				let [coordinate, intent] = input.args else {
					return Err(refuse(
						"release takes an exact custody coordinate and replacement intent",
					));
				};
				let coordinate =
					custody::Coordinate::decode(text(coordinate)?).map_err(|_| refuse("invalid custody coordinate"))?;
				record
					.custody
					.remove(coordinate)
					.ok_or_else(|| refuse("custody field is absent"))?;
				record
					.intent
					.replace_configuration(
						workspace::Intent::decode(text(intent)?).map_err(|_| refuse("invalid workspace intent"))?,
					)
					.map_err(refuse_configuration)?;
				records::replace(call, input, &mut record)?;
				Ok(Argument::Void)
			}
			"command" => commands::admit(&owner, call, input, record),

			_ => Err(refuse("unknown session method")),
		}
	}
}
