//! A target is a proposal. No status, observed identity or approval belongs here.
use super::*;
use crate::deployment::baseline::{Baseline, Member, Scope, schedule};

impl crate::deployment::Validated {
	pub(crate) fn explain(&self) -> io::Result<()> {
		write_target(io::stdout().lock(), &self.target, &self.generation)
	}
}

fn write_target(mut out: impl Write, cfg: &Baseline, generation: &str) -> io::Result<()> {
	let target = serde_json::to_value(cfg)?;
	let names = |keys: &[String]| {
		keys.iter()
			.map(|key| session_name(&target, key))
			.collect::<Vec<_>>()
			.join(", ")
	};
	writeln!(out, "Proposed settings (offline)")?;
	writeln!(out, "Shared session  {}", cfg.owner)?;
	for op in &cfg.operations {
		writeln!(
			out,
			"  {} receives directory {}",
			session_name(&target, &op.session),
			op.capability
		)?;
	}
	let schedule = cfg.schedule(&Scope::All).map_err(|e| io::Error::other(e.to_string()))?;
	let seats = schedule::seats(&schedule.dependencies);
	if !cfg.rooms.is_empty() {
		writeln!(
			out,
			"\nChanging the member list won’t remove anyone who already joined."
		)?;
	}
	for room in &cfg.rooms {
		writeln!(out, "\n#{} ({})", room.name, room.policy.preset())?;
		writeln!(out, "  Manager  {}", session_name(&target, &room.manager))?;
		let named = room.members.named_with_rules();
		if !named.is_empty() {
			writeln!(out, "  Named session keys  {}", named.join(", "))?;
		}
		for rule in room.members.rules() {
			writeln!(out, "  Membership rule  {rule}")?;
		}
		if let Some(keys) = seats.get(room.name.as_str()) {
			let members = keys.iter().map(|key| session_name(&target, key)).collect::<Vec<_>>();
			writeln!(out, "  Planned members  {}", members.join(", "))?;
		} else {
			writeln!(out, "  Planned members  None selected")?;
		}
		if !room.admit.is_empty() {
			writeln!(out, "  Admission list  {}", names(&room.admit))?;
		}
	}
	if !cfg.bots.is_empty() {
		writeln!(out, "\nBots")?;
	}
	for (key, member) in &cfg.bots {
		match member {
			Member::Running(spec) => {
				writeln!(out, "  {}", label(&format!("bot/{key}"), &target))?;
				if !spec.operators.is_empty() {
					writeln!(out, "    Operated by {}", names(&spec.operators))?;
				}
			}
			Member::Stopped {} => writeln!(out, "  {key} (stop and keep its data)")?,
			Member::Removed {} => writeln!(out, "  {key} (permanent removal on approved host apply)")?,
		}
	}
	writeln!(out, "\nGeneration  {generation}")
}

#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn a_proposal_separates_membership_from_admission_and_retirement() -> crate::deployment::Result<()> {
		let input = serde_json::json!({
			"owner":"pat",
			"bots":{
				"desk":{"state":"running","nickname":"scout","harness":"claude","permission":"safe","operators":["@shared"]},
				"writer":{"state":"running","harness":"pi","permission":"full"},
				"old":{"state":"removed"}
			},
			"rooms":[{"name":"landing","manager":"writer","policy":"private","members":["desk",{"kind":"bot","harness":"claude"}]},{"name":"notes","manager":"desk","policy":"private","members":["@shared"],"admit":["writer"]}]
		});
		let checked = crate::deployment::validate_target(&serde_json::to_vec(&input)?)?;
		let mut bytes = vec![];
		write_target(&mut bytes, &checked.target, &checked.generation)?;
		let text = String::from_utf8(bytes)?;
		assert!(text.contains("Named session keys  desk\n  Membership rule  Bots marked running using claude"));
		assert!(text.contains("  Planned members  scout\n\n#notes"));
		assert!(text.contains("#notes (private)\n  Manager  scout\n  Planned members  pat\n  Admission list  writer"));
		assert!(text.contains("scout [key desk] (claude, safe mode)\n    Operated by pat"));
		assert!(text.contains("old (permanent removal on approved host apply)"));
		assert!(text.ends_with(&format!("Generation  {}\n", checked.generation)));
		Ok(())
	}
}
