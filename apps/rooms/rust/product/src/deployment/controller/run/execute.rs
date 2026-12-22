//! Inspect independent steps concurrently, then apply one approved change at
//! a time. Only a verified handle may be used by a dependent step.
use super::*;
use futures_util::{StreamExt, stream};
use live::{Batch, Handles};
use schedule::Layer;

impl Run<'_> {
	pub(super) async fn survey(&mut self, deployment: &Deployment<'_>, layers: &[Layer]) -> Result<()> {
		let admission = self.admission();
		self.checking()?;
		let mut handles = Handles::snapshot(deployment.root).await?;
		for layer in layers {
			let mut batch = Batch::default();
			let ready: Vec<_> = layer.iter().filter(|key| self.ready(key)).collect();
			let mut reads = stream::iter(ready)
				.map(|e| {
					let h = &handles;
					async move { (e, e.read(deployment, h, admission).await) }
				})
				.buffered(4);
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
		layers: &[Layer],
		approved: Approved,
	) {
		let admission = self.admission();
		let mut live = Handles::default();
		for key in layers.iter().flatten() {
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
			if read.observation.changes.is_empty() {
				self.report.observe(key, &live.install(read));
				continue;
			}
			if let Err(e) = read.perform(writer, deployment, &live).await {
				self.report.fail(true, key, &e, key.remedy());
				return;
			}
			match key.read(deployment, &live, admission).await {
				Ok(after) if after.observation.changes.is_empty() => {
					self.report.observe(key, &live.install(after));
				}
				Ok(after)
					if matches!(key, Step::Room(_))
						&& matches!(after.observation.changes.as_slice(), [Change::Policy { .. }]) =>
				{
					self.report.block(
						key,
						"Management is restored. Review the remaining policy change before applying it.".into(),
					);
					return;
				}
				Ok(_) => {
					self.report.block(
						key,
						"The change could not be verified. Check the resource before trying again.".into(),
					);
					return;
				}
				Err(e) => {
					self.report.fail(true, key, &e, key.remedy());
					return;
				}
			}
		}
	}
}
