//! Inspect independent steps concurrently, then apply one approved change at
//! a time. Only a verified handle may be used by a dependent step.
use super::*;
use crate::deployment::{Fault, provider::RemovalState};
use futures_util::{StreamExt, stream};
use live::{Batch, Handles};

impl Run<'_> {
	pub(super) async fn survey<P: Provider>(
		&mut self,
		original: &Deployment<'_, P>,
		writer: Option<&host::Writer<'_>>,
		steps: &[Step],
		removals: Vec<std::sync::Arc<str>>,
	) -> Result<()> {
		let mut retiring = Vec::new();
		let admission = self.admission();
		self.checking()?;
		let (snapshot, mut inventory) = tokio::join!(
			original.provider.snapshot(original.root),
			original.provider.removals(original.root, &removals)
		);
		let provider = snapshot?;
		let deployment = &Deployment {
			provider: &provider,
			..*original
		};
		let mut handles = Handles::default();
		if let Err(error) = &inventory {
			eprintln!("Removal inventory failed: {error}");
		}
		for name in removals {
			let status = match inventory.as_mut().ok().and_then(|rows| rows.remove(name.as_ref())) {
				Some(None) => Ok(()),
				Some(Some(row)) if row.state == RemovalState::Blocked => Err(Fault::Said(row.reason)),
				Some(Some(remaining)) => {
					self.report.pending_removal(name.clone(), vec![remaining.reason]);
					retiring.push(name);
					continue;
				}
				None => Err("Could not verify removal".into()),
			};
			self.report.removal(name, status);
		}
		for layer in steps.chunk_by(Step::same_layer) {
			let mut batch = Batch::new();
			let ready: Vec<_> = layer.iter().filter(|key| self.ready(key)).collect();
			// The report is keyed by step. A slow read need not hold up
			// other checks in this layer or delay a withdrawal check.
			let mut reads = stream::iter(ready)
				.map(|e| {
					let h = &handles;
					async move { (e, e.read(deployment, h, admission).await) }
				})
				.buffer_unordered(4);
			while let Some((entry, result)) = reads.next().await {
				self.checking()?;
				match result {
					Ok(read) => self.observe(entry, batch.retain(read)),
					Err(e) => {
						self.report.fail(false, entry, &e, entry.remedy());
					}
				}
			}
			drop(reads);
			batch.install(&mut handles);
		}
		self.prepare(original, writer, steps, retiring).await
	}
	pub(super) async fn apply<P: Provider>(
		&mut self,
		deployment: &Deployment<'_, P>,
		writer: &host::Writer<'_>,
		steps: &[Step],
		approved: Approved,
	) {
		let admission = self.admission();
		let mut live = Handles::default();
		for key in steps {
			let read = match key.read(deployment, &live, admission).await {
				Ok(read) => read,
				Err(e) => {
					self.report.fail(false, key, &e, key.remedy());
					return;
				}
			};
			if !approved.covers(key, &read.observation) {
				self.report.block(
					key,
					"The resource changed after this plan was made. A new check will show the current plan.".into(),
				);
				return;
			}
			if !self.proceed(key, &read.observation) {
				return;
			}
			if read.observation.change().is_none() {
				self.report.observe(key, &live.install(read));
				continue;
			}
			let before = match read.perform(writer, deployment, &live).await {
				Ok(before) => before,
				Err(e) => {
					self.report.fail(true, key, &e, key.remedy());
					return;
				}
			};
			let after = match key.read(deployment, &live, admission).await {
				Ok(after) => after,
				Err(e) => {
					self.report.fail(true, key, &e, key.remedy());
					return;
				}
			};
			if let Err(reason) = before.verify(&after.observation) {
				self.report.block(key, reason.into());
				return;
			}
			self.report.observe(key, &live.install(after));
		}
		// Only a fully verified replacement fleet can retire its predecessors.
		for item in approved.destroy {
			let name = item.bot.as_str().into();
			if let Err(error) = item.perform(deployment, writer, &self.offer.generation).await {
				self.report.fail(
					true,
					&Step::Remove(name),
					&error,
					"Review the remaining work before retrying.",
				);
				break;
			}
			self.report.removal(name, Ok(()));
		}
		// Verify successful deletions even if a later one failed. Never
		// turn a failed or unattempted removal into evidence of absence.
		let keys: Vec<_> = self.report.confirmed_absent().cloned().collect();
		if !keys.is_empty() {
			let mut inventory = deployment.provider.removals(deployment.root, &keys).await.ok();
			for name in keys {
				if !matches!(
					inventory.as_mut().and_then(|rows| rows.remove(name.as_ref())),
					Some(None)
				) {
					self.report.removal(
						name,
						Err("Cannot confirm absence after apply. Review a fresh plan.".into()),
					);
				}
			}
			let verified: Vec<_> = self.report.absent_managed().cloned().collect();
			if !verified.is_empty()
				&& let Err(error) = self.clear_records(writer, &verified)
			{
				self.report.fail(
					true,
					&Step::Deployment,
					&error,
					"Review the remaining management records.",
				);
			}
		}
	}

	fn clear_records(&mut self, writer: &host::Writer<'_>, verified: &[std::sync::Arc<str>]) -> Result<()> {
		// A new project may have been recorded during this same apply.
		self.report.managed = host::Managed::read(writer.root)?;
		self.report.managed.forget(writer, verified)
	}
}
