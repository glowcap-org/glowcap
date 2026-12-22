//! A target is a proposal. No status, observed identity or approval belongs here.
use super::*;
use crate::deployment::baseline::{Baseline, Member, Members};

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
	for room in &cfg.rooms {
		writeln!(out, "\n#{} ({})", room.name, room.policy.preset())?;
		writeln!(out, "  Manager  {}", session_name(&target, &room.manager))?;
		match &room.members {
			Members::All => writeln!(out, "  Members  All running bots, including future additions")?,
			Members::Named(keys) if !keys.is_empty() => writeln!(out, "  Members  {}", names(keys))?,
			_ => {}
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
			Member::Removed {} => writeln!(out, "  {key} (removal requires separate host confirmation)")?,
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
			"rooms":[{"name":"notes","manager":"desk","policy":"private","members":["@shared"],"admit":["writer"]}]
		});
		let checked = crate::deployment::validate_target(&serde_json::to_vec(&input)?)?;
		let mut bytes = vec![];
		write_target(&mut bytes, &checked.target, &checked.generation)?;
		let text = String::from_utf8(bytes)?;
		assert!(text.contains("#notes (private)\n  Manager  scout\n  Members  pat\n  Admission list  writer"));
		assert!(text.contains("scout [key desk] (claude, safe mode)\n    Operated by pat"));
		assert!(text.contains("old (removal requires separate host confirmation)"));
		assert!(text.ends_with(&format!("Generation  {}\n", checked.generation)));
		Ok(())
	}
}
