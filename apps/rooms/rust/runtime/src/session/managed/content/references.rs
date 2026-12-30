//! One preparation plan restores exact workspace custody before invocation.
use super::*;

impl<P: Tasks + Deadline + Clone + 'static> SessionContent<P> {
	pub(super) fn reference_requests(&self, input: Invocation<'_>) -> Result<Vec<ReferenceRequest>> {
		let private = continuing::private(input);
		let input = continuing::input(self, input)?;
		if private && input.verb == "acquire-activity" {
			let owner = self.owner(input.verb)?;
			let location = activity::room_invitation_candidate(&owner, input)?;
			let mut requests = activity::references(&owner, input, &records::metadata(input)?)?;
			requests.push(ReferenceRequest::RestorePage {
				page: location
					.page
					.checked_sub(1)
					.ok_or_else(|| refuse("invalid directory custody page"))?,
				field: location.field,
			});
			return Ok(requests);
		}
		if input.verb == "restore-custody" {
			return super::super::retained::references(input, &self.owner(input.verb)?.writer.root()?);
		}
		if input.verb == super::super::recovery_access::GRANT && input.args.len() == 1 {
			return Ok(Vec::new());
		}
		if matches!(
			input.verb,
			"file-reader"
				| "resource-key"
				| "bridge-witnesses"
				| "activity-reader"
				| "activity-file"
				| "resynchronize-discovery"
				| "retry-membership"
				| rooms_glowcap::live::HOSTING
				| rooms_glowcap::live::FOLLOWING
				| rooms_glowcap::live::CALLING
		) {
			return Ok(Vec::new());
		}
		input.graph.ok_or_else(|| refuse("session graph is not prepared"))?;
		if matches!(
			input.verb,
			"discovery-selected"
				| "signaling-selected"
				| super::super::recovery_access::GRANT
				| rooms_glowcap::client::direct::continuation::RECOVERY_READER
				| super::super::continuation::VERB
				| "initialize"
				| "retire-host-registrations"
				| "replaceWorkspace"
				| "release"
				| "forget-bridge"
				| "settle-history-erasure"
				| "retention-intent"
				| "snapshot"
		) {
			return Ok(Vec::new());
		}
		let metadata = records::metadata(input)?;
		let selected = input.args.first().and_then(Argument::as_str).and_then(|id| {
			metadata
				.effects
				.as_slice()
				.iter()
				.find(|receipt| receipt.operation.text().as_str() == Some(id))
		});
		let mut requests: Vec<_> = match input.verb {
			"retire-room-authority" => {
				authority::requirement(input, &self.owner(input.verb)?.writer.root()?)?;
				authority::references(input, &metadata)?
			}
			"inert-effects" | "release-inert-effect" => {
				super::inert::references(input, &self.owner(input.verb)?.writer.root()?, &metadata)?
			}
			verb if direct_thread::handles(verb) => {
				direct_thread::references(input, &self.owner(input.verb)?.writer.root()?, &metadata)?
			}
			"record-inbox" => {
				recording::authorize(input, &self.owner(input.verb)?.writer.root()?)?;
				let record = &metadata;
				inbox::references(recording::callback(input)?, record)?
			}
			"acquire-activity" | "activity-recipe" | "retain-incoming" => {
				activity::references(&self.owner(input.verb)?, input, &metadata)?
			}
			"addressed-snapshot" => snapshot::references(&metadata)?,
			"typing-sender" | "thread-publisher" => presence::references(input, &metadata)?,
			"signaling-route" => signaling::references(input, &metadata)?,
			"room-membership-ready" | "room-membership-reader" => listed_room::ready_references(input, &metadata)?,
			"join-listed-room" => listed_room::references(input, &metadata)?,
			"directory-reader" => discovery::references(input, &metadata)?,
			"check-discovery" => discovery::admission_references(input, &metadata)?,
			"sendFiles" | "refileLine" => uploads::references(input, &metadata)?,
			"submit-bridge" | "bridge-reapplication" => bridge::references(input, &metadata)?,
			"archive-reader"
			| "history-reader"
			| "bridge-form-reader"
			| "room-members-reader"
			| "room-author-reader"
			| "workspace-history-reader"
			| "custody-recipe"
			| "direct-route"
			| "export-configuration"
			| "archive-issuer-reader"
			| "operations-reader"
			| "trace-snapshot"
			| reads::ARRIVES_BESIDE
			| "room-identity-reader" => reads::references(input, &metadata)?,
			"observe-archive-connection" => archive_connection::references(&metadata)?,
			"observe-direct-connection" => connection::references(input, &metadata)?,
			"check-inbox" => inbox::references(input, &metadata)?,
			"check-outgoing-line" => outgoing_line::references(input, &metadata)?,
			"accept-direct-introduction" | "adopt-direct-route" => introduction::references(input, &metadata)?,
			"import" | "acquire-workspace" => acquisition::references(input, &metadata)?,
			"effect-status"
			| super::receipts::SETTLEMENT_STATUS
			| "effect-result"
			| "effect-reader"
			| "settle-effect" => {
				let receipt = selected.ok_or_else(|| refuse("unknown effect"))?;
				vec![restore_source(receipt)?]
			}
			"effect-intent" | "effect-holder" | "release-effect" => {
				selected.map(restore_source).transpose()?.into_iter().collect()
			}
			"effect-adopted" | "resume-effect" => {
				vec![restore_source(selected.ok_or_else(|| refuse("unknown effect"))?)?]
			}
			"effect-inventory" => metadata
				.effects
				.as_slice()
				.iter()
				.map(restore_source)
				.collect::<Result<_>>()?,
			"held-effects" => metadata
				.effects
				.as_slice()
				.iter()
				.filter(|receipt| effects::keeps_place(receipt))
				.map(restore_source)
				.collect::<Result<_>>()?,
			"import-result" | "acquire-result-workspace" | "acquire-created-room" => {
				imports::references(input, &metadata)?
			}
			"command" => match selected {
				Some(receipt) => vec![restore_source(receipt)?],
				None => {
					let record = &metadata;
					let declared = values(input.args);
					let request = Request::parse(&declared).map_err(|error| loam::refusal(error.to_string()))?;
					if local::recognizes(request.route()) {
						return Ok(Vec::new());
					}
					if super::super::archive_sharing::recognizes(request.route()) {
						return super::super::archive_sharing::references(input, record);
					}
					if super::super::manager_recovery::recognizes(request.route()) {
						return super::super::manager_recovery::references(input, record);
					}
					let dispatch = dispatch(input.args)?;
					// Revocation and room sharing read the selected recipe's URI.
					let recipe = dispatch.revokes_selected() || dispatch.offers_selected().is_some();
					let targets = match dispatch.targets(&record.intent) {
						Ok(targets) => targets,
						// No seat to restore yet. Invocation answers with a coded
						// refusal before reserving an effect or dispatching it.
						Err(_)
							if commands::acquiring_post_seat(
								&*self.owner(input.verb)?,
								&request,
								&record.intent,
								&record.effects,
							) =>
						{
							return Ok(Vec::new());
						}
						Err(_) => return Err(refuse("effect target is not selected in this workspace")),
					};
					let outgoing = super::super::outgoing::references(input, record, targets[0])?;
					let mut restored = targets
						.into_iter()
						.enumerate()
						.map(|(index, coordinate)| {
							let target = record
								.custody
								.get(coordinate)
								.ok_or_else(|| refuse("effect target custody is absent"))?;
							let location = records::location(&target);
							let page = location
								.page
								.checked_sub(1)
								.ok_or_else(|| refuse("invalid effect target page"))?;
							Ok(if recipe && index == 1 {
								ReferenceRequest::RestorePageWithUri {
									page,
									field: location.field,
								}
							} else {
								ReferenceRequest::RestorePage {
									page,
									field: location.field,
								}
							})
						})
						.collect::<Result<Vec<_>>>()?;
					restored.extend(outgoing);
					restored
				}
			},
			_ => return Err(refuse("unknown session method")),
		};
		if matches!(input.verb, "effect-result" | "settle-effect") {
			let receipt = selected.ok_or_else(|| refuse("unknown effect"))?;
			requests.extend(results::result_requests(&receipt.outcome)?);
		}
		if input.verb == "settle-effect" {
			let [_, source, _, outcome, _] = input.args else {
				return Err(refuse("invalid private settlement"));
			};
			let source = Ref::try_from(source).map_err(|_| refuse("original source required"))?;
			let committed = matches!(
				selected.ok_or_else(|| refuse("unknown effect"))?.outcome,
				Outcome::Committed { .. }
			);
			requests.extend(results::saves(outcome, &source, committed)?);
		}
		let restores = requests
			.iter()
			.filter(|request| {
				matches!(
					request,
					ReferenceRequest::Restore(_)
						| ReferenceRequest::RestorePage { .. }
						| ReferenceRequest::RestorePageWithUri { .. }
						| ReferenceRequest::InspectPageUri { .. }
				)
			})
			.count();
		if restores > super::super::profile::MAX_RESTORES
			|| requests.len() - restores > session::records::FIELDS_PER_PAGE
		{
			return Err(refuse("reference preparation exceeds the session profile"));
		}
		Ok(requests)
	}
}
