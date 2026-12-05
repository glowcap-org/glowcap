//! The ceiling decides what the operator already allowed or refused, and
//! leaves open only a request a person may still decide, offering no choice
//! that outlasts the request.
use super::*;
use rooms_testing::scratch::Scratch;

fn options() -> Value {
	json!([
		{"optionId": "once", "name": "Allow", "kind": "allow_once"},
		{"optionId": "always", "name": "Always allow", "kind": "allow_always"},
		{"optionId": "no", "name": "Reject", "kind": "reject_once"},
	])
}

fn asking(kind: &str, paths: &[&str], options: Value) -> Value {
	let locations: Vec<Value> = paths.iter().map(|path| json!({"path": path})).collect();
	json!({
		"sessionId": "s",
		"title": "Look around",
		"subject": {"type": "tool_call", "toolCall": {"toolCallId": "t", "kind": kind, "locations": locations}},
		"options": options,
	})
}

#[test]
fn a_full_bot_allows_once_when_it_can_and_declines_what_offers_no_allowing() {
	let ceiling = Ceiling::new(Permission::Full, "/nowhere");
	assert_eq!(
		ceiling.verdict(&asking("execute", &[], options())),
		Verdict::Decided(selected("once"))
	);
	let always = json!([{"optionId": "a", "name": "Always", "kind": "allow_always"}]);
	assert_eq!(
		ceiling.verdict(&asking("execute", &[], always)),
		Verdict::Decided(selected("a"))
	);
	let rejects = json!([{"optionId": "r", "name": "Never", "kind": "reject_always"}]);
	assert_eq!(
		ceiling.verdict(&asking("execute", &[], rejects)),
		Verdict::Decided(selected("r"))
	);
	assert_eq!(
		ceiling.verdict(&asking("execute", &[], json!([]))),
		Verdict::Decided(cancelled())
	);
}

#[test]
fn a_safe_bot_allows_reading_inside_its_workdir_and_asks_about_the_rest() {
	let root = Scratch::create("bot-ceiling");
	let workdir = root.join("work");
	std::fs::create_dir(&workdir).unwrap();
	std::fs::write(workdir.join("a.txt"), "a").unwrap();
	std::fs::write(root.join("secret.txt"), "s").unwrap();
	std::os::unix::fs::symlink(root.join("secret.txt"), workdir.join("out.txt")).unwrap();
	let inside = workdir.join("a.txt");
	let inside = inside.to_str().unwrap();
	let ceiling = Ceiling::new(Permission::Safe, workdir.to_str().unwrap());
	assert_eq!(
		ceiling.verdict(&asking("read", &[inside], options())),
		Verdict::Decided(selected("once"))
	);
	assert_eq!(
		ceiling.verdict(&asking("think", &[], options())),
		Verdict::Decided(selected("once"))
	);
	let open = Verdict::Open {
		prompt: "Look around".into(),
		choices: vec![("Allow".into(), "once".into()), ("Reject".into(), "no".into())],
		decline: selected("no"),
	};
	let link = workdir.join("out.txt");
	let missing = workdir.join("missing.txt");
	for (kind, paths) in [
		("read", vec![link.to_str().unwrap()]),
		("read", vec![inside, "/etc/hostname"]),
		("search", vec![missing.to_str().unwrap()]),
		("search", vec!["a.txt"]),
		("read", vec![]),
		("edit", vec![inside]),
	] {
		assert_eq!(
			ceiling.verdict(&asking(kind, &paths, options())),
			open,
			"{kind} {paths:?}"
		);
	}
	let only_always = json!([{"optionId": "a", "name": "Always", "kind": "allow_always"}]);
	assert_eq!(
		ceiling.verdict(&asking("edit", &[inside], only_always)),
		Verdict::Decided(cancelled()),
		"a request that can only be allowed for good is declined"
	);
}

#[test]
fn a_command_permission_shows_its_v2_title_and_description_and_offers_understood_choices() {
	let ceiling = Ceiling::new(Permission::Safe, "/nowhere");
	let mut params = asking("think", &[], options());
	params["subject"]["type"] = json!("command");
	params["title"] = json!("Run the formatter?");
	params["description"] = json!("It will edit tracked files.");
	params["options"]
		.as_array_mut()
		.unwrap()
		.push(json!({"optionId": "new", "name": "Future", "kind": "_future"}));
	let Verdict::Open { prompt, choices, .. } = ceiling.verdict(&params) else {
		panic!("the command needs approval")
	};
	assert_eq!(prompt, "Run the formatter?\n\nIt will edit tracked files.");
	assert_eq!(
		choices,
		[("Allow".into(), "once".into()), ("Reject".into(), "no".into())]
	);

	params["options"][1]["optionId"] = json!("once");
	assert_eq!(
		ceiling.verdict(&params),
		Verdict::Decided(cancelled()),
		"an ambiguous identifier can authorize neither option"
	);
}
