//! Membership is a union over configured sessions. Only the controller
//! resolves selectors. A match grants a seat, never a role or admission grant.
use super::{
	Deserialize, Result, SHARED, ordered,
	profile::{self, Bot},
};
use serde::Serialize;

#[derive(Serialize, Clone, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub(in crate::deployment) enum Members {
	// This existing target spelling always means bots, even with a bot manager.
	All,
	#[serde(untagged)]
	List(Vec<Selector>),
}

// Serde also accepts {"all":null} for a unit variant. Require the literal
// string so a malformed object cannot enroll every bot.
impl<'de> Deserialize<'de> for Members {
	fn deserialize<D: serde::Deserializer<'de>>(input: D) -> std::result::Result<Self, D::Error> {
		#[derive(Deserialize)]
		#[serde(
			untagged,
			expecting = "expected a list of session keys or membership rules. Use kind session or kind bot with optional project and harness strings"
		)]
		enum Input {
			Name(String),
			List(#[serde(deserialize_with = "ordered")] Vec<Selector>),
		}
		match Input::deserialize(input)? {
			Input::Name(name) if name == "all" => Ok(Self::All),
			Input::List(entries) => Ok(Self::List(entries)),
			_ => Err(serde::de::Error::custom("expected a member list or \"all\"")),
		}
	}
}
impl Default for Members {
	fn default() -> Self {
		Self::List(vec![])
	}
}

#[derive(Deserialize, Serialize, Clone, PartialEq, Eq, PartialOrd, Ord)]
#[serde(untagged)]
pub(in crate::deployment) enum Selector {
	Key(String),
	Match(Rule),
}

#[derive(Deserialize, Serialize, Clone, PartialEq, Eq, PartialOrd, Ord)]
#[serde(tag = "kind", rename_all = "lowercase", deny_unknown_fields)]
pub(in crate::deployment) enum Rule {
	Session {},
	Bot {
		#[serde(default, deserialize_with = "filter", skip_serializing_if = "Option::is_none")]
		project: Option<String>,
		#[serde(default, deserialize_with = "filter", skip_serializing_if = "Option::is_none")]
		harness: Option<String>,
	},
}

// Null must not silently turn a restricted match into a wildcard.
fn filter<'de, D: serde::Deserializer<'de>>(input: D) -> std::result::Result<Option<String>, D::Error> {
	String::deserialize(input).map(Some)
}
impl Members {
	pub(super) fn validate(&self, manager: &str, session: impl Fn(&str) -> bool) -> Result<()> {
		let Self::List(entries) = self else { return Ok(()) };
		if !entries.is_sorted_by(|a, b| a < b) {
			return Err("duplicate room member or rule".into());
		}
		let mut rules = 0;
		for entry in entries {
			match entry {
				Selector::Key(name) => {
					if manager == name || !session(name) {
						return Err("undeclared room member or redundant manager".into());
					}
				}
				Selector::Match(rule) => {
					rules += 1;
					if rules > 64 {
						return Err("at most 64 membership rules per room".into());
					}
					if let Rule::Bot { project, harness } = rule {
						if let Some(name) = project {
							profile::validate_project(name)?;
						}
						if let Some(value) = harness
							&& !profile::known_harness(value)
						{
							return Err("unknown bot harness in membership rule".into());
						}
					}
				}
			}
		}
		Ok(())
	}
	pub(in crate::deployment) fn includes(&self, key: &str, bot: Option<&Bot>) -> bool {
		match self {
			Self::All => bot.is_some(),
			Self::List(entries) => entries.iter().any(|entry| match entry {
				Selector::Key(name) => name == key,
				Selector::Match(Rule::Session {}) => key == SHARED || bot.is_some(),
				Selector::Match(Rule::Bot { project, harness }) => bot.is_some_and(|spec| {
					project.as_ref().is_none_or(|name| spec.project.as_ref() == Some(name))
						&& harness.as_ref().is_none_or(|value| spec.harness == *value)
				}),
			}),
		}
	}
	pub(in crate::deployment) fn insert(&mut self, name: &str) -> Result<()> {
		let Self::List(entries) = self else {
			return Err("already covered by the membership rule".into());
		};
		let key = Selector::Key(name.into());
		if let Err(index) = entries.binary_search(&key) {
			entries.insert(index, key);
		}
		Ok(())
	}
	pub(in crate::deployment) fn named_with_rules(&self) -> Vec<&str> {
		let Self::List(entries) = self else { return vec![] };
		if !matches!(entries.last(), Some(Selector::Match(_))) {
			return vec![];
		}
		entries
			.iter()
			.filter_map(|entry| match entry {
				Selector::Key(key) => Some(key.as_str()),
				Selector::Match(_) => None,
			})
			.collect()
	}
	pub(in crate::deployment) fn rules(&self) -> Vec<String> {
		let Self::List(entries) = self else {
			return vec!["All bots marked running".into()];
		};
		entries
			.iter()
			.filter_map(|entry| {
				Some(match entry {
					Selector::Key(_) => return None,
					Selector::Match(Rule::Session {}) => "Shared session and all bots marked running".into(),
					Selector::Match(Rule::Bot { project, harness }) => {
						let mut rule = "Bots marked running".to_owned();
						if let Some(value) = project {
							rule.push_str(&format!(" in project {value}"));
						}
						if let Some(value) = harness {
							rule.push_str(&format!(" using {value}"));
						}
						rule
					}
				})
			})
			.collect()
	}
}

#[cfg(test)]
mod tests {
	use super::super::{Baseline, Scope, schedule};
	use super::*;
	use serde_json::{Value, json};

	fn target(members: Value) -> Result<Baseline> {
		let cfg: Baseline = serde_json::from_value(json!({
			"owner":"pat",
			"bots":{
				"desk":{"state":"running","project":"a","harness":"pi","permission":"full"},
				"other":{"state":"running","project":"b","harness":"pi","permission":"full"},
				"writer":{"state":"running","project":"a","harness":"claude","permission":"safe"},
				"manager":{"state":"running","harness":"pi","permission":"full"},
				"offline":{"state":"stopped"},
				"old":{"state":"removed"}
			},
			"rooms":[{"name":"work","manager":"manager","policy":"private","members":members}]
		}))?;
		cfg.validate()?;
		Ok(cfg)
	}
	#[test]
	fn filters_intersect_and_overlapping_entries_grant_one_seat() -> Result<()> {
		let rule = json!({"kind":"bot","project":"a","harness":"pi"});
		let cfg = target(json!(["desk", rule, "@shared"]))?;
		let plan = cfg.schedule(&Scope::All)?;
		assert_eq!(schedule::seats(&plan.dependencies)["work"], ["@shared", "desk"]);
		assert_eq!(
			cfg.generation()?,
			target(json!([rule, "@shared", "desk"]))?.generation()?
		);
		for (members, seats) in [
			(json!([rule]), vec!["desk"]),
			(
				json!([{"kind":"bot","project":"a"},"other"]),
				vec!["desk", "other", "writer"],
			),
			(json!([{"kind":"session"}]), vec!["@shared", "desk", "other", "writer"]),
			(json!([{"kind":"bot"}]), vec!["desk", "other", "writer"]),
			(json!("all"), vec!["desk", "other", "writer"]),
		] {
			let plan = target(members)?.schedule(&Scope::All)?;
			assert_eq!(schedule::seats(&plan.dependencies)["work"], seats);
		}
		Ok(())
	}

	#[test]
	fn malformed_filters_cannot_widen_access() {
		assert!(target(json!({"all":null})).is_err());
		for rule in [
			json!({}),
			json!({"kind":"bot","project":null}),
			json!({"kind":"bot","project":""}),
			json!({"kind":"bot","harnes":"pi"}),
			json!({"kind":"session","project":"a"}),
			json!({"kind":"bot","harness":"other"}),
			json!({"kind":"unknown"}),
		] {
			assert!(target(json!([rule])).is_err(), "{rule}");
		}
	}
}
