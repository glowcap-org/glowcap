//! Shared session composition over either physical Loam backend. Trusted
//! startup metadata names the private root and independent live marker only.
use super::Session;
use glowcap::{
	Argument, CaptpVersion, Host, Locator, Ref, Result,
	loam::{self, Attachment, ControlPowers, LiveMarker, Resource, Scope, Store},
};
use rooms_application::content::session;
use rooms_glowcap::client::{Deadline, Tasks, access::Control, workspace::Workspace};
use std::future::Future;

/// Private embedding metadata, separate from exported workspace intent. These
/// names select the actual committed root. They contain no grant inventory,
/// bearer links, endpoint reconstruction recipe or policy mirror.
#[derive(Clone, Copy)]
pub struct StartupAnchor {
	pub resource: Resource,
	pub marker: Option<LiveMarker>,
}
impl StartupAnchor {
	pub const BYTES: usize = 133;
	pub fn encode(self) -> [u8; Self::BYTES] {
		let mut bytes = [0; Self::BYTES];
		bytes[..99].copy_from_slice(&self.resource.encode());
		if let Some(marker) = self.marker {
			bytes[99] = 1;
			bytes[100..].copy_from_slice(&marker.encode());
		}
		bytes
	}
	pub fn decode(bytes: [u8; Self::BYTES]) -> Result<Self> {
		let marker = match bytes[99] {
			0 if bytes[100..].iter().all(|byte| *byte == 0) => None,
			1 => Some(LiveMarker::decode(
				bytes[100..]
					.try_into()
					.map_err(|_| loam::refusal("invalid private session startup anchor"))?,
			)),
			_ => return Err(loam::refusal("invalid private session startup anchor")),
		};
		Ok(Self {
			resource: Resource::decode(
				bytes[..99]
					.try_into()
					.map_err(|_| loam::refusal("invalid private session startup anchor"))?,
			),
			marker,
		})
	}
}

/// One owner for the callback, workers, attachment and Store. Transport and
/// Host lifetime stay with the embedding. Public use and control are separate
/// children. The private root never leaves this owner.
pub struct Opened<P: Tasks + Deadline + Clone + 'static> {
	store: Store,
	attachment: Attachment,
	session: Session<P>,
	host: Host,
	platform: P,
	access: Option<(Ref, Ref)>,
	anchor: StartupAnchor,
	activity: Option<super::WorkspaceActivity<P>>,
}
impl<P: Tasks + Deadline + Clone + 'static> Opened<P> {
	/// The embedding commits the returned marker in its trusted bootstrap owner
	/// before this method exposes public custody. Failure closes the complete
	/// composition. No grant set is restored and no independent worker is added.
	pub async fn open<F: Future<Output = Result<()>>>(
		store: Store,
		host: Host,
		platform: P,
		anchor: StartupAnchor,
		options: &super::BootstrapOptions,
		persist: impl FnOnce(StartupAnchor) -> F,
	) -> core::result::Result<Self, crate::Error>
	where
		P: crate::wall_clock::WallClock,
	{
		let session = Session::new(host.clone(), platform.clone(), options.reply_bytes);
		let attachment = store.attach(&host, vec![session.registration()])?;
		let mut owner = Self {
			store,
			attachment,
			session,
			host,
			platform,
			access: None,
			anchor,
			activity: None,
		};
		if let Err(error) = owner.start(options, persist).await {
			return Err(crate::cleanup::failed(crate::Error::from(error), owner.close().await));
		}
		Ok(owner)
	}
	async fn start<F: Future<Output = Result<()>>>(
		&mut self,
		options: &super::BootstrapOptions,
		persist: impl FnOnce(StartupAnchor) -> F,
	) -> Result<()> {
		let (root, private_control) = self.attachment.restore(self.anchor.resource).await?;
		self.session.bind(root.clone(), private_control)?;
		// A confirmed lifetime comes first: ordinary private calls share the
		// storage lane with startup and do not carry it to completion.
		let incarnation = self
			.attachment
			.start_live(self.anchor.marker, options.live_capacity)
			.await?;
		self.session.initialize().await?;
		// start_live establishes a fresh Host lifetime. Directory registrations
		// and direct routes still select callbacks owned by its predecessor.
		// Retire them atomically before a viewer can mistake saved fields for
		// readiness while supervisors install and register the new callbacks.
		self.session
			.state
			.writer
			.idempotent("retire-host-registrations", &[])
			.await?;
		self.anchor.marker = Some(incarnation.marker());
		self.session.activity().bind_incarnation(incarnation)?;
		persist(self.anchor).await?;
		self.access = Some(public_branch(&self.host, &root).await?);
		if !options.publish_original {
			// Accesses issued from the branch keep names of their own.
			self.host
				.send(&root, "retire-names", &[i64::from(PUBLIC_BRANCH).into()])
				.await?;
		}
		// Records no earlier collection has seen count as growth, so their
		// collection starts with the session and runs in its small batches.
		let baseline = if options.count_stored {
			0
		} else {
			self.store.record_bytes()?
		};
		self.attachment.collect_after(
			baseline,
			super::COLLECTION_GROWTH_BYTES,
			super::profile::COLLECTION_STEPS,
		)?;
		Ok(())
	}
	pub fn session(&self) -> &Session<P> {
		&self.session
	}
	pub fn workspace(&self) -> Result<Workspace<P>> {
		Ok(Workspace::local(
			self.host.clone(),
			self.platform.clone(),
			self.access()?.clone(),
		))
	}
	pub fn management(&self) -> Result<Control<P>> {
		Ok(Control::local(
			self.host.clone(),
			self.platform.clone(),
			self.control()?.clone(),
		))
	}
	pub fn access(&self) -> Result<&Ref> {
		self.access
			.as_ref()
			.map(|held| &held.0)
			.ok_or_else(|| loam::refusal("session is closed"))
	}
	pub fn control(&self) -> Result<&Ref> {
		self.access
			.as_ref()
			.map(|held| &held.1)
			.ok_or_else(|| loam::refusal("session is closed"))
	}
	pub fn anchor(&self) -> StartupAnchor {
		self.anchor
	}
	/// Retain the workspace observer alongside its attachment. The embedding
	/// supplies its reachable member route and owns synchronous presentation.
	/// Every membership still uses its saved original initiating source.
	pub fn supervise_workspace<E: crate::entropy::Entropy + 'static>(
		&mut self,
		locator: &str,
		entropy: E,
		kinds: super::MembershipKinds,
		receive: impl FnMut(&super::MembershipTarget) -> super::MembershipReceiver + 'static,
		report: impl FnMut(core::result::Result<&super::MembershipReport, crate::Error>) + 'static,
	) -> core::result::Result<&super::WorkspaceActivity<P>, crate::Error>
	where
		P: crate::clock::Clock,
	{
		if self.activity.is_some() {
			return Err(crate::Error::busy("Workspace realization is already owned"));
		}
		let activity = self
			.session
			.supervise_workspace(self.access()?, locator, entropy, kinds, receive, report)?;
		Ok(self.activity.insert(activity))
	}
	pub fn activity(&self) -> Option<&super::WorkspaceActivity<P>> {
		self.activity.as_ref()
	}
	/// Failure retains the exact activity and cancellation custody for retry.
	pub async fn stop_activity(&mut self) -> core::result::Result<(), crate::Error> {
		if let Some(activity) = self.activity.as_mut() {
			activity.close().await?;
			self.activity.take();
		}
		Ok(())
	}
	/// Shared publication state is persisted on demand. Locator formatting
	/// neither restores a grant inventory nor derives authority from a name.
	pub async fn publish(&self, locator: &Locator) -> Result<String> {
		self.publish_reference(locator, self.access()?).await
	}
	pub async fn publish_management(&self, locator: &Locator) -> Result<String> {
		self.publish_reference(locator, self.control()?).await
	}
	async fn publish_reference(&self, locator: &Locator, reference: &Ref) -> Result<String> {
		let name = self.host.send(reference, "durable-name", &[]).await?;
		let name = name
			.as_str()
			.ok_or_else(|| loam::refusal("session returned no publication name"))?;
		glowcap::format_sturdyref(locator, name.as_bytes(), CaptpVersion::V1_0)
	}
	/// A failed worker or storage close remains owned for exact recovery and a
	/// later close attempt. Closing follows effect, attachment, Store order.
	pub async fn close(&mut self) -> core::result::Result<(), crate::Error> {
		self.stop_activity()
			.await
			.map_err(|error| error.with_context("closing workspace activity"))?;
		self.session
			.close()
			.await
			.map_err(|error| error.with_context("closing session workers"))?;
		self.access.take();
		self.attachment
			.close()
			.await
			.map_err(|error| error.with_context("closing session attachment"))?;
		#[cfg(not(target_arch = "wasm32"))]
		self.store
			.close()
			.map_err(|error| error.with_context("closing session storage"))?;
		#[cfg(target_arch = "wasm32")]
		self.store
			.close()
			.await
			.map_err(|error| error.with_context("closing session storage"))?;
		Ok(())
	}
}

/// The private root derives exactly one public branch, under this sequence.
const PUBLIC_BRANCH: u32 = 1;

async fn public_branch(host: &Host, root: &Ref) -> Result<(Ref, Ref)> {
	let policy = rooms_glowcap::policy::descriptor()?;
	let wide = policy.value_for_kind(
		session::KIND,
		&session::SUPPORTED
			.iter()
			.map(|permission| permission.key())
			.collect::<Vec<_>>(),
		&[],
	)?;
	let powers = ControlPowers {
		inspect: true,
		issue_ceiling: Some(wide),
		delegate_control: true,
		pause: true,
		resume: true,
		revoke: true,
		policy_ceiling: Some(wide),
	};
	// The fixed sequence and immutable terms recover the same receipt on every
	// physical reopen;
	// clients issue descendants through the returned control, never this root.
	let reply = host
		.send(
			root,
			"derive-managed",
			&wide.managed_derive_arguments(PUBLIC_BRANCH, Scope::Object, 3, powers),
		)
		.await?;
	let Some([Argument::Reference(access), Argument::Reference(control)]) = reply.as_list() else {
		return Err(loam::refusal("session startup returned no public branch"));
	};

	Ok((access.clone(), control.clone()))
}

#[cfg(not(target_arch = "wasm32"))]
pub enum ReleaseState {
	Clear,
	Held,
	Pending,
	Departure,
}

/// Read the committed graph before startup has a chance to retire any
/// registration. Only the private owner can restore this resource.
#[cfg(not(target_arch = "wasm32"))]
pub async fn inspect_release<P: Deadline + Clone + 'static>(
	mut store: Store,
	host: &Host,
	anchor: StartupAnchor,
	platform: P,
) -> Result<ReleaseState> {
	let mut attachment = store.attach(host, vec![super::content::inspection()])?;
	let result = async {
		let (root, _) = attachment.restore(anchor.resource).await?;
		match host.send(&root, "inspect-release", &[]).await?.as_str() {
			Some("held") => return Ok(ReleaseState::Held),
			Some("pending") => return Ok(ReleaseState::Pending),
			Some("departure") => return Ok(ReleaseState::Departure),
			Some("clear") => (),
			_ => return Err(loam::refusal("invalid release inspection")),
		}
		// Startup persists the anchor before deriving its only branch. Never
		// turn an interrupted bootstrap into a first issuance during preview.
		if host.send(&root, "derivation-sequence", &[]).await?.as_i64() != Some(2) {
			return Err(loam::refusal("unconfirmed public session branch"));
		}
		let (_, management) = public_branch(host, &root).await?;
		let control = Control::local(host.clone(), platform, management);
		let mut cursor: Option<Vec<u8>> = None;
		for _ in 0..32 {
			let page = control
				.inventory(cursor.as_deref(), 32)
				.await
				.map_err(|_| loam::refusal("cannot inspect stopped grants"))?;
			if page
				.view()
				.rows()
				.any(|g| g.status != glowcap::loam::AccessStatus::Revoked)
			{
				return Ok(ReleaseState::Held);
			}
			let Some(next) = page.view().cursor else {
				return Ok(ReleaseState::Clear);
			};
			cursor = Some(next.to_vec());
		}
		Err(loam::refusal("grant inventory too large"))
	}
	.await;
	attachment.close().await?;
	store.close()?;
	result
}
