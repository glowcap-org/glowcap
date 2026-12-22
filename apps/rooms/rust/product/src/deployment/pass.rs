//! Observe independent members concurrently. Keep mutations in dependency order.
use super::*;
use futures_util::{StreamExt, stream};

fn record(report: &mut Run<'_>, phase: Phase, name: &str, result: Result<Vec<String>>) {
	match result {
		Ok(changes) => report.record(phase, name, changes),
		Err(e) => report.fail(
			phase,
			name,
			e.as_ref(),
			"Check bots status and the member session. Let active turns finish before restarting.",
		),
	}
}
impl Deployment<'_> {
	pub(super) async fn pass(&self, phase: Phase, report: &mut Run<'_>) {
		let apply = phase == Phase::Apply;
		let cfg = self.cfg;
		let owner = "owner";
		let change_owner = apply && report.planned(owner);
		if apply && !report.boundary(change_owner.then_some(owner)) {
			return;
		}
		report.event(phase, owner, "checking", "shared session and directory access");
		let shared = match bounded(self.owner(if apply && !change_owner { Phase::Verify } else { phase }, report)).await
		{
			Ok(w) => w,
			Err(e) => {
				report.fail(
					phase,
					owner,
					e.as_ref(),
					"Check deployment status, home directory and existing grants.",
				);
				for r in &cfg.rooms {
					report.event(
						phase,
						&format!("room/{}", r.name),
						"skipped",
						"shared session unavailable",
					);
				}
				for m in cfg.bots.keys() {
					report.event(phase, &format!("bot/{m}"), "skipped", "shared session unavailable");
				}
				return;
			}
		};
		let mut targets = Vec::new();
		let mut unavailable = BTreeSet::new();
		for desired in &cfg.rooms {
			let name = &format!("room/{}", desired.name);
			let mut changes = vec![];
			let change_room = apply && report.planned(name);
			if apply && !report.boundary(change_room.then_some(name)) {
				return;
			}
			let target = if let Some(w) = &shared {
				report.event(phase, name, "checking", "management, membership and policy");
				let result = bounded(rooms::target(self.root, self.rt, w, desired, change_room, &mut changes)).await;
				match result {
					Ok(target) => target,
					Err(e) => {
						report.fail(
							phase,
							name,
							e.as_ref(),
							"Check the room identity and manager seat before retrying.",
						);
						unavailable.insert(&desired.name);
						continue;
					}
				}
			} else {
				changes.push(format!(
					"manage #{} as {} after registration",
					desired.name, desired.policy
				));
				None
			};
			report.record(if apply && !change_room { Phase::Verify } else { phase }, name, changes);
			targets.push((desired, target));
		}
		// Reads use independent member sessions. Writes also acquire grants in
		// the shared workspace, so they must commit in order.
		let mut ready = Vec::new();
		for member in cfg.bots.keys() {
			let name = format!("bot/{member}");
			if cfg
				.rooms
				.iter()
				.any(|r| unavailable.contains(&r.name) && r.members.includes(member))
			{
				report.event(phase, &name, "skipped", "required room unavailable");
			} else if !apply || report.planned(&name) {
				ready.push((member, name));
			}
		}
		let observe = async |(member, name): (&String, String)| {
			let mut changes = vec![];
			let result = self
				.member(member, shared.as_ref(), &targets, apply, &mut changes)
				.await;
			(name, result.map(|_| changes))
		};
		if apply {
			for entry in ready {
				if !report.boundary(Some(&entry.1)) {
					return;
				}
				report.event(phase, &entry.1, "reconciling", "member profile, service and seats");
				let (name, result) = observe(entry).await;
				record(report, phase, &name, result);
			}
		} else {
			let mut work = stream::iter(ready).map(observe).buffered(4);
			while let Some((name, result)) = work.next().await {
				record(report, phase, &name, result);
			}
		}
		for retired in &cfg.retire {
			let name = &format!("retire/{retired}");
			if report.failed && apply {
				report.event(phase, name, "skipped", "retain until replacements succeed");
				continue;
			}
			if apply && !report.planned(name) {
				continue;
			}
			if apply && !report.boundary(Some(name)) {
				return;
			}
			let mut changes = vec![];
			match members::retire(self.root, retired, apply, &mut changes).await {
				Ok(()) => report.record(phase, name, changes),
				Err(e) => report.fail(phase, name, e.as_ref(), "Inspect active work before stopping this bot."),
			}
		}
	}
}
