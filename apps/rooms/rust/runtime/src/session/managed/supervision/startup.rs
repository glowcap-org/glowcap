//! Membership startup installs one callback, admits its effect and acquires the result.
use super::*;
use crate::session::managed::awaited::Sent;
impl<P: Tasks + Deadline + Clone + 'static> Worker<P> {
	pub(super) async fn run(
		&mut self,
		(mut installation, mut source): (rooms_glowcap::client::workspace::Acquisition<P>, realization::Source<P>),
		original_source: realization::Source<P>,
		target: &Target,
		operation: &str,
		mut permit: Permit<P>,
		budget: Rc<Budget<P>>,
	) -> Result<()> {
		let workspace = source.workspace().clone();
		loop {
			match self.changes.ready().await {
				Ok(()) => break,
				Err(failure) => {
					if !self.failed(failure).await? {
						return Ok(());
					}
				}
			}
		}
		let mut conflicts = 0;
		while !*self.stopping.borrow() {
			let result = tokio::select! {
				biased;
				_ = self.stopping.changed() => return Ok(()),
				result = installation.submit() => result,
			};
			match result {
				Ok(()) => break,
				Err(rooms_glowcap::client::Error::WorkspaceConflict) => {
					conflicts += 1;
					if conflicts == 4 {
						return Err(Error::stale("Membership installation repeatedly conflicted"));
					}
					// Only proved absence permits a new candidate. Recheck the
					// original source and selection, retaining the same callback.
					(installation, source) = original_source
						.prepare_inbox(&self.writer.root()?, &self.selected, self.inbox.reference())
						.await?;
				}
				Err(error) => {
					// Exact actor admission confirms installation after a lost
					// acknowledgment even if unrelated intent changed meanwhile.
					if workspace
						.check_inbox(&self.selected, self.inbox.reference())
						.await
						.is_ok()
					{
						break;
					}
					if !self.failed(Error::from(error)).await? {
						return Ok(());
					}
				}
			}
		}
		if *self.stopping.borrow() {
			return Ok(());
		}
		self.installed = true;
		drop(installation);
		drop(original_source);
		// Lifetime observation precedes readiness. A refused or unanswered
		// ready call cannot keep a lost direct route looking usable forever.
		if !self.observe_direct_connection(operation).await? {
			return Ok(());
		}
		let selected = self.selected.clone();
		let mut attempt = 0;
		let mut conflicts = 0;
		let mut admission = operation.to_owned();
		let sent = 'admission: loop {
			budget.select_admission(operation, &admission)?;
			// The worker reads this admission's receipt back after it settles,
			// so the session keeps its answer if the receipt leaves first.
			let awaiting = self.awaited.wait(&admission);
			let Some(command) = self
				.stage(|| async {
					match &selected {
						workspace::InboxSelection::Direct { inbox, .. } => {
							source.announce_direct(&admission, *inbox).await
						}
						workspace::InboxSelection::Directory { inbox, .. } => {
							let Target::Directory { locator, .. } = target else {
								unreachable!()
							};
							source.register(&admission, locator, *inbox).await
						}
						workspace::InboxSelection::Room { inbox, .. } => source.subscribe(&admission, *inbox).await,
					}
				})
				.await?
			else {
				return Ok(());
			};
			let sent = Sent::new(command, awaiting);
			self.submission = Some(sent.command().start_submission());
			let admitted = loop {
				let result = tokio::select! {
					biased;
					_ = self.stopping.changed() => return Ok(()),
					result = self.submission.as_mut().ok_or_else(|| Error::closed("Membership admission observation is not owned"))?.within(
						&self.platform,
						rooms_application::room::authority::REQUEST_TIMEOUT_MS,
					) => result,
				};
				match result {
					Some(Ok(status)) => {
						self.submission.take();
						break status;
					}
					Some(Err(failure)) => {
						self.submission.take();
						if !self.failed(Error::from(failure)).await? {
							return Ok(());
						}
						self.submission = Some(sent.command().start_submission());
					}
					None => {
						// Retry lends the same receiver. A deadline gives no evidence
						// that a remote admission failed or that redispatch is safe.
						if !self
							.failed(Error::uncertain("Membership admission remains pending"))
							.await?
						{
							return Ok(());
						}
					}
				}
			};
			if admitted == EffectStatus::Conflict {
				// The rejected attempt installed no continuation or receipt. Prepare
				// a new operation through Source, which rechecks the exact original
				// row, callback and source before reading its new revision.
				conflicts += 1;
				attempt += 1;
				if conflicts == 4 {
					return Err(Error::stale("Membership admission repeatedly conflicted"));
				}
				admission = format!("{operation}:{attempt}");
				continue;
			}
			loop {
				let Some(status) = self
					.stage(|| async { sent.status().await.map_err(Error::from) })
					.await?
				else {
					return Ok(());
				};
				match status {
					EffectStatus::Committed => break 'admission sent,
					EffectStatus::Unsent => {
						// A terminal refusal proves no dispatch. Reuse this exact
						// worker, selection and finite window for a fresh admission.
						let failure = sent
							.result()
							.await
							.err()
							.map(Error::from)
							.unwrap_or_else(|| Error::uncertain("Membership was not sent"));
						drop(sent);
						let occupied = matches!(target, Target::Directory { .. }) && failure.refused_nickname();
						let advice = failure.admission_retry();
						self.ready.send_replace(Some(Err(failure)));
						if occupied {
							drop(permit);
							if !self.retry_wait().await? {
								return Ok(());
							}
							permit = Permit::resume(&budget).await;
							if !self.retry_selection_current().await? {
								return Ok(());
							}
						} else if let Some(advice) = advice {
							if !self.retry_after(advice.retry_ms).await? {
								return Ok(());
							}
						} else {
							self.recovery.recover();
							return Ok(());
						}
						attempt += 1;
						admission = format!("{operation}:{attempt}");
						self.ready.send_replace(None);
						continue 'admission;
					}
					EffectStatus::Pending => {
						if !self.changed().await? {
							return Ok(());
						}
					}
					_ => match self.release_answered(&sent).await? {
						None => return Ok(()),
						Some((false, _)) => {}
						Some((true, answered)) => {
							// This failure stands, so the recovery timer leaves it
							// alone, and the wait gives up its startup place so
							// other memberships start meanwhile.
							drop(sent);
							use rooms_application::failure::FailureCode;
							// The page offers Reconnect for a direct conversation whose
							// opening is unknown, whatever its peer answered.
							let refused = answered.filter(|_| !matches!(target, Target::Direct));
							let waits = refused.is_some() || matches!(target, Target::Direct);
							self.ready.send_replace(Some(Err(refused.unwrap_or_else(|| {
								Error::coded(
									match target {
										Target::Room { .. } => FailureCode::JoinUncertain,
										Target::Directory { .. } => FailureCode::RegistrationUncertain,
										Target::Direct => FailureCode::DirectUncertain,
									},
									"the membership admission's outcome is unknown",
								)
							}))));
							drop(permit);
							// A room or a directory answers a join asked again on
							// this connection with the seat the first one made, so
							// the worker asks again itself when the answer was
							// lost. A refusal the peer answered with would come
							// back the same, and opening a direct conversation
							// again could open a second one, so only the person's
							// retry asks those again.
							let asked = if waits {
								self.retry_wait().await?
							} else {
								self.ask_again().await?
							};
							if !asked {
								return Ok(());
							}
							permit = Permit::resume(&budget).await;
							if !self.retry_selection_current().await? {
								return Ok(());
							}
							attempt += 1;
							admission = format!("{operation}:{attempt}");
							self.ready.send_replace(None);
							continue 'admission;
						}
					},
				}
			}
		};
		#[cfg(feature = "test-support")]
		if matches!(target, Target::Room { .. }) {
			tokio::select! {
				biased;
				_ = self.stopping.changed() => return Ok(()),
				() = crate::session::fault::before_room_seat() => {}
			}
		}
		if !matches!(target, Target::Direct) {
			let mut conflicts = 0;
			let lifetime = self.retirement.clone();
			'acquire: loop {
				let Some(acquisition) = self
					.stage(|| async {
						match target {
							Target::Direct => unreachable!("direct readiness returns no new authority"),
							Target::Directory { name, .. } => source.acquire_registration(sent.command(), *name).await,
							Target::Room {
								seat, subject, files, ..
							} => {
								let reply = sent.result().await.map_err(Error::from)?;
								let Some([data, Argument::List(_)]) = reply.as_list() else {
									return Err(Error::uncertain("Membership has no committed result"));
								};
								let membership: results::Membership = serde_json::from_str(
									data.as_str()
										.ok_or_else(|| Error::invalid("Invalid membership result"))?,
								)
								.map_err(|_| Error::invalid("Invalid membership result"))?;
								if let Some((profile, _)) = lifetime.as_ref().and_then(|owner| owner.profile.as_ref()) {
									profile.posts.set(
										membership.kind == rooms_application::room::policy::MembershipKind::Participant
											&& !source.room_nick()?.is_empty(),
									);
								}
								source
									.acquire_membership(
										sent.command(),
										realization::MembershipDestinations {
											seat: *seat,
											subject: membership.subject.map(|_| *subject),
											files: membership.files.map(|_| *files),
										},
									)
									.await
							}
						}
					})
					.await?
				else {
					return Ok(());
				};
				while !*self.stopping.borrow() {
					let result = tokio::select! {
						biased;
						_ = self.stopping.changed() => return Ok(()),
						result = acquisition.submit() => result,
					};
					match result {
						Ok(()) => break,
						Err(rooms_glowcap::client::Error::WorkspaceConflict) => {
							conflicts += 1;
							if conflicts == 4 {
								return Err(Error::stale("Membership result acquisition repeatedly conflicted"));
							}
							continue 'acquire;
						}
						Err(error) => {
							if !self.failed(Error::from(error)).await? {
								return Ok(());
							}
						}
					}
				}
				if *self.stopping.borrow() {
					return Ok(());
				}
				drop(acquisition);
				break;
			}
		}
		drop(sent);
		drop(permit);
		self.live.set(true);
		if !self.apply_preferences(operation, None).await? {
			return Ok(());
		}
		self.ready.send_replace(Some(Ok(())));
		loop {
			if !self.observe_direct_connection(operation).await? || !self.changed().await? {
				return Ok(());
			}
			let snapshot = {
				let _inspection = self.changes.inspect().await;
				workspace.owner_snapshot(&self.writer.root()?).await
			};
			match snapshot {
				Ok(snapshot) if !self.selected.matches(&snapshot.intent) => {
					return Ok(());
				}
				Ok(snapshot) => {
					if !self.apply_preferences(operation, Some(snapshot)).await? {
						return Ok(());
					}
				}
				// Pause or narrowing never authorizes a replacement source. The
				// inbox's shared check refuses until this exact source resumes.
				Err(_) => {}
			}
		}
	}
}
