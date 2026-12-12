//! The first one-shot run must identify its continuing provider session.
use super::*;

#[tokio::test]
async fn a_new_one_shot_shared_run_needs_a_session_to_deliver_its_answer() {
	let dirs = Dirs::new("bot-runner-missing-session");
	for (program, expected) in [
		(
			"printf 'F:done\n'",
			Finish::SessionNotSaved("the provider answered without naming its session".into()),
		),
		(
			"printf 'A:sign in\n'",
			Finish::Failed(FailureKind::SignIn, "sign in".into()),
		),
		(
			"printf 'E:crashed\n'",
			Finish::Failed(FailureKind::Crash, "crashed".into()),
		),
	] {
		let harness = Script(program);
		let (_keep, mut shutdown) = watch::channel(false);
		let ran = run(
			&harness,
			harness.invocation(&dummy_turn(&dirs.work)),
			silent().observing_session(|_| panic!("the provider reported no session")),
			&dirs.place(),
			Duration::from_secs(5),
			&mut shutdown,
			&mut |_| {},
		)
		.await
		.unwrap();
		assert_eq!(ran.finish, expected);
	}
}
