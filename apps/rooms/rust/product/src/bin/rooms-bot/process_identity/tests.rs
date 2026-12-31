use super::*;

/// Only a definite "no such process, or another start" reads as gone. A
/// verb in another namespace is never judged.
#[cfg(target_os = "linux")]
#[test]
fn a_verb_is_gone_only_when_its_process_definitely_is() {
	let mut child = std::process::Command::new("sleep").arg("30").spawn().unwrap();
	let verb = VerbProcess::of(child.id()).unwrap();
	assert_eq!(verb.presence(), Presence::Alive);
	assert_eq!(VerbProcess::this_process().unwrap().presence(), Presence::Alive);
	let reused = VerbProcess {
		identity: Identity {
			start: verb.identity.start + 1,
			..verb.identity.clone()
		},
		..verb.clone()
	};
	assert_eq!(reused.presence(), Presence::Gone, "another start is another process");
	let foreign = VerbProcess {
		namespace: "pid:[0]".into(),
		..verb.clone()
	};
	assert!(
		matches!(foreign.presence(), Presence::Unknown(_)),
		"another namespace is not judged"
	);
	child.kill().unwrap();
	child.wait().unwrap();
	assert_eq!(verb.presence(), Presence::Gone, "a reaped process is gone");
}

#[cfg(not(target_os = "linux"))]
#[test]
fn a_platform_without_process_identity_cannot_judge_a_recorded_verb() {
	assert_eq!(VerbProcess::this_process(), None);
	let recorded: VerbProcess =
		serde_json::from_str(r#"{"pid":42,"identity":{"boot":"earlier","start":1},"namespace":"pid:[1]"}"#).unwrap();
	assert!(matches!(recorded.presence(), Presence::Unknown(_)));
}
