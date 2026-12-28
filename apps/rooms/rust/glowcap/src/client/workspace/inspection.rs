//! Readers preserve exact session admission while forwarding bounded operations
//! descriptions. A publication query reads Loam's actual saved recipe.
use super::super::direct::continuation::{ContinuationReply, REDEEMER, Redemption, Verb};
use super::*;
use rooms_application::{
	content::session::records::continuation::Route,
	server::operations::operator::{Category, ReferenceKind, view},
	session::operations::{self, mutation::Kind},
};

impl<D: Deadline + Clone> Workspace<D> {
	/// Inspect the exact live leases selected by this workspace. The peering
	/// issuer cannot enumerate someone else's publications on our behalf.
	pub async fn peering_snapshot(&self) -> Result<operations::Snapshot, Error> {
		let selected = self.snapshot().await?.intent.peering;
		let mut rows = Vec::with_capacity(selected.as_slice().len());
		for row in selected.as_slice() {
			let coordinate = custody::Coordinate {
				role: custody::Role::PublicationLease,
				key: row.lease.retag(),
			};
			let reader = self.operations_reader(coordinate, Some(Kind::Peering)).await?;
			let phase = reader.publication_phase().await?;
			rows.push(serde_json::json!({"id":row.id,"name":row.name,"source":row.directory,"phase":phase}));
		}
		if self.snapshot().await?.intent.peering != selected {
			return Err(loam::refusal("publication lease selection changed during inspection").into());
		}
		operations::Snapshot::decode(
			operations::Capability::Peering,
			&serde_json::to_string(&rows).map_err(|_| loam::refusal("invalid publication snapshot"))?,
		)
		.map_err(|error| loam::refusal(error.to_string()).into())
	}
	pub async fn trace_snapshot(&self, selected: custody::Coordinate) -> Result<operations::Snapshot, Error> {
		let value = self
			.call("trace-snapshot", &[coordinate_text(selected)?.into(), "trace".into()])
			.await?;
		operations::Snapshot::decode(
			operations::Capability::Trace,
			value.as_str().ok_or_else(|| loam::refusal("invalid trace snapshot"))?,
		)
		.map_err(|error| loam::refusal(error.to_string()).into())
	}
	pub async fn issued_archive_shares(&self) -> Result<Vec<super::super::archive::ShareView>, Error> {
		let reference = self.call("archive-issuer-reader", &[]).await?;
		if matches!(reference, Argument::Void) {
			return Ok(Vec::new());
		}
		let reference = Ref::try_from(&reference).map_err(|_| loam::refusal("invalid archive issuer reader"))?;
		super::super::archive::Archive::through(self.caller.clone(), reference)
			.shares()
			.await
	}
	pub async fn custody_recipe(&self, coordinate: custody::Coordinate) -> Result<Option<String>, Error> {
		self.optional_text("custody-recipe", coordinate).await
	}
	/// The transport an open direct line runs over, read from the session its
	/// installed route is exported on, or none while no live session carries it.
	pub async fn direct_route(&self, coordinate: custody::Coordinate) -> Result<Option<String>, Error> {
		self.optional_text("direct-route", coordinate).await
	}
	/// The standing watch received on the exact installed direct route.
	pub async fn direct_thread_publication(&self, route: custody::Coordinate) -> Result<Option<String>, Error> {
		use rooms_application::direct::standing;
		let reader = self.reader(standing::READER, &[coordinate_text(route)?.into()]).await?;
		match self
			.caller
			.call(&reader, standing::READ, &[], "the direct thread inbox did not answer")
			.await?
		{
			Argument::Void => Ok(None),
			Argument::String(link) if rooms_application::room::subject::link_shaped(&link) => Ok(Some(link)),
			_ => Err(loam::refusal("invalid direct thread publication").into()),
		}
	}
	pub async fn publish_direct_thread(
		&self,
		route: custody::Coordinate,
		link: &str,
		present: bool,
	) -> Result<(), Error> {
		use rooms_application::direct::standing;
		let verb = if present { standing::PUBLISH } else { standing::WITHDRAW };
		self.call(verb, &[coordinate_text(route)?.into(), link.into()]).await?;
		Ok(())
	}
	/// Give the peer one pending turn's initial credential on the selected route.
	pub async fn offer_direct_continuation(
		&self,
		route: custody::FieldKey<custody::DirectAccess>,
		offer: &super::super::direct::continuation::Offer,
	) -> Result<(), Error> {
		use super::super::direct::continuation::{OFFER, SENDER};
		let coordinate = custody::Coordinate::new(custody::Role::DirectAccess, route);
		let sender = self.reader(SENDER, &[coordinate_text(coordinate)?.into()]).await?;
		let reply = self
			.caller
			.call(
				&sender,
				OFFER,
				&offer.arguments(),
				"the direct continuation inbox did not answer",
			)
			.await
			// A broken reply can carry peer-supplied text about the credential.
			.map_err(|_| Error::Observation("the direct continuation offer was not acknowledged".into()))?;
		if !matches!(reply, Argument::Void) {
			return Err(loam::refusal("invalid direct continuation acknowledgment").into());
		}
		Ok(())
	}
	/// Tell the asking workspace that the issuer's pending direct turn ended.
	pub async fn retire_direct_offer(&self, route: Route, turn: [u8; 32]) -> Result<(), Error> {
		use super::super::direct::continuation::{RETIRE, SENDER, retire_arguments};
		let access = custody::Coordinate::new(custody::Role::DirectAccess, route.access);
		let inbox = custody::Coordinate::new(custody::Role::DirectInbox, route.inbox);
		let sender = self
			.reader(
				SENDER,
				&[coordinate_text(access)?.into(), coordinate_text(inbox)?.into()],
			)
			.await?;
		let reply = self
			.caller
			.call(
				&sender,
				RETIRE,
				&retire_arguments(turn),
				"the direct continuation inbox did not answer",
			)
			.await
			.map_err(|_| Error::Observation("the direct continuation retirement was not acknowledged".into()))?;
		if !matches!(reply, Argument::Void) {
			return Err(loam::refusal("invalid direct continuation acknowledgment").into());
		}
		Ok(())
	}

	/// Ask the attached workspace to recover pending turns for this exact use.
	pub async fn resume_direct_turns(
		&self,
		route: Route,
	) -> Result<super::super::direct::continuation::RecoveredTurns, Error> {
		use super::super::direct::continuation::{RECOVER, RECOVERY_READER, RecoveredTurns};
		let access = custody::Coordinate::new(custody::Role::DirectAccess, route.access);
		let inbox = custody::Coordinate::new(custody::Role::DirectInbox, route.inbox);
		let reader = self
			.reader(
				RECOVERY_READER,
				&[coordinate_text(access)?.into(), coordinate_text(inbox)?.into()],
			)
			.await?;
		let result = self
			.caller
			.call(
				&reader,
				RECOVER,
				&[],
				"the workspace did not finish recovering its direct turns",
			)
			.await?;
		RecoveredTurns::decode(&result).ok_or_else(|| loam::refusal("invalid workspace direct recovery result").into())
	}

	/// Invoke one staged operation through the exact selected reciprocal route.
	pub async fn redeem_direct_continuation(
		&self,
		route: Route,
		verb: Verb,
		request: &Redemption,
	) -> Result<ContinuationReply, Error> {
		let access = custody::Coordinate::new(custody::Role::DirectAccess, route.access);
		let inbox = custody::Coordinate::new(custody::Role::DirectInbox, route.inbox);
		let reader = self
			.reader(
				REDEEMER,
				&[coordinate_text(access)?.into(), coordinate_text(inbox)?.into()],
			)
			.await
			.map_err(|_| loam::refusal("the direct continuation route was not admitted"))?;
		let reply = self
			.caller
			.call(
				&reader,
				verb.as_str(),
				&request.arguments(),
				"the direct continuation issuer did not answer",
			)
			.await
			// The peer can put credential material in a broken result.
			.map_err(|_| Error::Observation("the direct continuation result was not confirmed".into()))?;
		ContinuationReply::decode(&reply).ok_or_else(|| Error::Observation("invalid direct continuation result".into()))
	}
	async fn optional_text(
		&self,
		verb: &'static str,
		coordinate: custody::Coordinate,
	) -> Result<Option<String>, Error> {
		match self.call(verb, &[coordinate_text(coordinate)?.into()]).await? {
			Argument::Void => Ok(None),
			Argument::String(text) => Ok(Some(text)),
			_ => Err(loam::refusal(format!("invalid {verb} reply")).into()),
		}
	}
	pub async fn operations_reader(
		&self,
		coordinate: custody::Coordinate,
		kind: Option<Kind>,
	) -> Result<OperationsReader<D>, Error> {
		let kind_value = kind
			.map(|kind| {
				serde_json::to_value(kind)
					.ok()
					.and_then(|value| value.as_str().map(str::to_owned))
					.ok_or_else(|| loam::refusal("operations kind has no text form"))
			})
			.transpose()?;
		let reference = self
			.reader(
				"operations-reader",
				&[
					coordinate_text(coordinate)?.into(),
					kind_value.map_or(Argument::Void, Into::into),
				],
			)
			.await?;
		Ok(OperationsReader {
			caller: self.caller.clone(),
			reference,
			kind,
		})
	}
}
pub struct OperationsReader<D> {
	caller: Caller<D>,
	reference: Ref,
	kind: Option<Kind>,
}
impl<D: Deadline> OperationsReader<D> {
	pub async fn preview_forget_rooms(&self, query: &str) -> Result<view::ForgetPreview, Error> {
		view::validate_query("selected", query).map_err(|e| loam::refusal(e.to_string()))?;
		if self.kind.is_some() {
			return Err(loam::refusal("not an operator interface").into());
		}
		let value = self
			.call(
				rooms_application::server::operations::operator::verbs::PREVIEW_FORGET_ROOMS,
				&[query.into()],
			)
			.await?;
		let json = value
			.as_str()
			.ok_or_else(|| loam::refusal("invalid room forget preview"))?;
		view::ForgetPreview::decode(json).map_err(|error| loam::refusal(error.to_string()).into())
	}
	pub async fn publication_phase(&self) -> Result<operations::Phase, Error> {
		if self.kind != Some(Kind::Peering) {
			return Err(loam::refusal("not a publication lease reader").into());
		}
		let value = self
			.call(rooms_application::protocol_data::PUBLICATION_DESCRIBE, &[])
			.await?;
		serde_json::from_value(serde_json::Value::String(
			value
				.as_str()
				.ok_or_else(|| loam::refusal("invalid publication phase"))?
				.into(),
		))
		.map_err(|_| loam::refusal("invalid publication phase").into())
	}
	async fn call(&self, verb: &'static str, args: &[Argument]) -> Result<Argument, Error> {
		self.caller
			.call(
				&self.reference,
				verb,
				args,
				"the original operations reader did not answer",
			)
			.await
	}
	/// The deployment report, which a diagnostics or operator link reads.
	pub async fn deployment_snapshot(&self) -> Result<String, Error> {
		if !matches!(self.kind, None | Some(Kind::Diagnostics)) {
			return Err(loam::refusal("not a deployment report interface").into());
		}
		let raw = self
			.call(rooms_application::server::operations::operator::verbs::DEPLOYMENT, &[])
			.await?;
		Ok(raw
			.as_str()
			.filter(|s| s.len() <= rooms_application::server::operations::operator::deployment::MAX_VIEW)
			.ok_or_else(|| loam::refusal("invalid deployment report"))?
			.into())
	}
	pub async fn operator_snapshot(&self, query: &str, kind: Option<ReferenceKind>) -> Result<view::Snapshot, Error> {
		view::validate_query("selected", query).map_err(|e| loam::refusal(e.to_string()))?;
		if self.kind.is_some() {
			return Err(loam::refusal("not an operator interface").into());
		}
		let mut args = vec![query.into()];
		args.extend(kind.map(|kind| kind.name().into()));
		Ok(view::read_snapshot(&crate::Value(
			&self
				.call(rooms_application::server::operations::operator::verbs::SNAPSHOT, &args)
				.await?,
		))
		.map_err(|e| loam::refusal(e.to_string()))?)
	}
	/// The revision the operator lists moved to past `since`, or none when
	/// they stood for as long as the operator holds an ask.
	pub async fn operator_changed_since(&self, since: u64) -> Result<Option<u64>, Error> {
		if self.kind.is_some() {
			return Err(loam::refusal("not an operator interface").into());
		}
		let since = i64::try_from(since).map_err(|_| loam::refusal("invalid operator revision"))?;
		match self
			.call(
				rooms_application::server::operations::operator::verbs::CHANGED_SINCE,
				&[since.into()],
			)
			.await?
		{
			Argument::Void => Ok(None),
			Argument::Integer(moved) => u64::try_from(moved)
				.map(Some)
				.map_err(|_| loam::refusal("invalid operator revision").into()),
			_ => Err(loam::refusal("invalid operator revision").into()),
		}
	}
	pub async fn operator_page(
		&self,
		category: Category,
		cursor: &str,
		query: &str,
		kind: Option<ReferenceKind>,
	) -> Result<view::Page, Error> {
		view::validate_query("selected", query).map_err(|e| loam::refusal(e.to_string()))?;
		if self.kind.is_some()
			|| (kind.is_some() && category != Category::References)
			|| !rooms_application::server::operations::operator::page::fits(cursor)
		{
			return Err(loam::refusal("invalid operator page selection").into());
		}
		let mut args = vec![category.name().into(), cursor.into(), 32i64.into(), query.into()];
		args.extend(kind.map(|kind| kind.name().into()));
		Ok(view::read_page(
			category,
			&crate::Value(
				&self
					.call(rooms_application::server::operations::operator::verbs::SNAPSHOT, &args)
					.await?,
			),
		)
		.map_err(|e| loam::refusal(e.to_string()))?)
	}
	pub async fn snapshot(&self) -> Result<operations::Snapshot, Error> {
		match self.kind {
			Some(Kind::Listeners) => Ok(
				operations::wire::listeners(&crate::Value(&self.call("list", &[]).await?))
					.map_err(|e| loam::refusal(e.to_string()))?,
			),
			Some(Kind::Diagnostics) => Ok(operations::wire::diagnostics(&crate::Value(
				&self.call("snapshot", &[]).await?,
			))
			.map_err(|e| loam::refusal(e.to_string()))?),
			Some(kind @ (Kind::IrcGateway | Kind::IrcConnection)) => {
				let reply = self
					.call(
						if kind == Kind::IrcGateway {
							"snapshot"
						} else {
							"describe"
						},
						&[],
					)
					.await?;
				let raw = reply.as_str().ok_or_else(|| loam::refusal("invalid IRC description"))?;
				Ok(operations::Snapshot::Irc(Box::new(
					rooms_application::bridge::gateway::Description::decode(raw).map_err(loam::refusal)?,
				)))
			}
			_ => Err(loam::refusal("this interface has no operations snapshot").into()),
		}
	}
}
