//! Only the host sees the execution plan. Recompute it under the writer
//! lease on apply. No command, path or authority comes from the saved JSON.
use super::super::retirement::Destroy;
use super::*;
use serde::Serialize;
use sha2::{Digest, Sha256};

const FORMAT: &str = "rooms.execution.v1";

/// Only the preview is serializable. An apply retains the typed host
/// operations and never recovers authority by parsing a display row.
pub(super) enum Execution {
	Preview { digest: String, view: Value },
	Approved(Vec<Destroy>),
}

#[derive(Serialize)]
struct Action<'a> {
	resource: Step,
	action: &'static str,
	#[serde(flatten)]
	destroy: Option<&'a Destroy>,
}

// Include current prerequisites and their identities, not just rows with
// visible changes. A fresh report revision or a different renderer is immaterial.
fn fingerprint(
	root: &Path,
	generation: &str,
	node: Option<&str>,
	steps: &[Step],
	plan: &Plan,
	destroy: &[Destroy],
	managed: &host::Managed,
) -> Result<String> {
	let material = (
		FORMAT,
		root.as_os_str().as_encoded_bytes(),
		generation,
		node,
		steps,
		plan,
		managed,
		destroy.iter().map(Destroy::identity).collect::<Vec<_>>(),
	);
	Ok(rooms_application::fields::lower_hex(&Sha256::digest(
		serde_json::to_vec(&material)?,
	)))
}
impl Run<'_> {
	pub(super) async fn prepare<P: Provider>(
		&mut self,
		deployment: &Deployment<'_, P>,
		writer: Option<&host::Writer<'_>>,
		steps: &[Step],
		retiring: Vec<std::sync::Arc<str>>,
	) -> Result<()> {
		let Caller::Host {
			node, apply, confirm, ..
		} = self.caller
		else {
			return Ok(());
		};
		let preview_lease;
		let writer = if !retiring.is_empty() && writer.is_none() {
			preview_lease = host::Writer::acquire(deployment.root)?;
			Some(&preview_lease)
		} else {
			writer
		};
		let mut destroy = vec![];
		for name in retiring {
			let writer = writer.ok_or("Missing removal lease.")?;
			match Destroy::review(deployment, writer, &name, &self.offer.generation, &self.report.managed).await {
				Ok(item) => {
					self.report.pending_removal(name, item.describe());
					destroy.push(item);
				}
				Err(error) => self.report.removal(name, Err(error)),
			}
		}
		if self.report.failed() {
			return Ok(());
		}
		let plan = &self.offer.actions;
		let digest = fingerprint(
			deployment.root,
			&self.offer.generation,
			node,
			steps,
			plan,
			&destroy,
			&self.report.managed,
		)?;
		if apply {
			if let Some(approval) = confirm {
				if approval != digest {
					return Err("Plan changed. Review a fresh plan before applying.".into());
				}
			} else if !destroy.is_empty() {
				return Err("Permanent removal requires the digest from a fresh plan. Run configure, then --apply --confirm DIGEST.".into());
			}
			self.execution = Some(Execution::Approved(destroy));
			return Ok(());
		}
		let actions: Vec<_> = steps
			.iter()
			.filter_map(|step| {
				Some(Action {
					resource: step.clone(),
					action: plan.get(step)?.change()?.action(),
					destroy: None,
				})
			})
			.chain(self.report.absent_managed().map(|name| Action {
				resource: Step::Remove(name.clone()),
				action: "forget",
				destroy: None,
			}))
			.chain(destroy.iter().map(|item| Action {
				resource: Step::Remove(item.bot.as_str().into()),
				action: "destroy",
				destroy: Some(item),
			}))
			.collect();
		self.execution = Some(Execution::Preview {
			digest,
			view: json!({"format":FORMAT,"actions":actions}),
		});
		Ok(())
	}
}

#[test]
fn approval_binds_scope_host_and_unchanged_dependencies() -> Result<()> {
	let steps = [Step::Owner];
	let digest = |root: &str, node: Option<&str>, identity: &str| {
		let plan = Plan::from([(Step::Owner, Observation::new(Some(identity.into()), None))]);
		fingerprint(
			Path::new(root),
			"saved",
			node,
			&steps,
			&plan,
			&[],
			&host::Managed::default(),
		)
	};
	let reviewed = digest("/one", None, "a")?;
	assert_eq!(reviewed, digest("/one", None, "a")?);
	assert_ne!(reviewed, digest("/two", None, "a")?);
	assert_ne!(reviewed, digest("/one", Some("owner"), "a")?);
	assert_ne!(reviewed, digest("/one", None, "b")?);
	Ok(())
}
