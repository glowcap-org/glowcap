//! Inspect independent steps concurrently, then apply one approved change at
//! a time. Only a verified handle may be used by a dependent step.
use super::*;
use futures_util::{StreamExt, stream};
use live::{Batch, Handles};

impl Run<'_> {
	pub(super) async fn survey(
		&mut self,
		deployment: &Deployment<'_>,
		steps: &[Step],
		removals: Vec<std::sync::Arc<str>>,
	) -> Result<()> {
		let admission = self.admission();
		self.checking()?;
		let (handles, mut inventory) = tokio::join!(
			Handles::snapshot(deployment.root),
			host::removals(deployment.root, &removals)
		);
		let mut handles = handles?;
		if let Err(error) = &inventory {
			eprintln!("Removal inventory failed: {error}");
		}
		for name in removals {
			let status = match inventory.as_mut().ok().and_then(|rows| rows.remove(name.as_ref())) {
				Some(None) => Ok(()),
				Some(Some(remaining)) => Err(crate::deployment::Fault::Said(remaining.reason)),
				None => Err("Could not verify removal".into()),
			};
			self.report.removal(name, status);
		}
		for layer in steps.chunk_by(Step::same_layer) {
			let mut batch = Batch::default();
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
		Ok(())
	}
	pub(super) async fn apply(
		&mut self,
		deployment: &Deployment<'_>,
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
				self.report.block(key, "Resource changed. Review a new plan.".into());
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
	}
}
