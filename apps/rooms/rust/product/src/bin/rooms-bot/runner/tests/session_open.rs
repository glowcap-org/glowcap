//! A one-shot shared run must identify its continuing provider session.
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

#[tokio::test]
async fn a_one_shot_shared_run_stops_at_the_first_different_session_id() {
	let dirs = Dirs::new("bot-runner-session-mismatch");
	for resumed in [false, true] {
		let harness =
			Script("printf 'S:expected\nS:unexpected\nT:other session output\nS:expected\nF:answer\n'; exec sleep 20");
		let mut invocation = harness.invocation(&dummy_turn(&dirs.work));
		invocation.resume = resumed.then(|| "expected".into());
		let mut saved = None;
		let told = if resumed {
			silent()
		} else {
			silent().observing_session(|id| {
				saved = Some(id.to_owned());
				Ok(())
			})
		};
		let mut steps = Vec::new();
		let (_keep, mut shutdown) = watch::channel(false);
		let ran = run(
			&harness,
			invocation,
			told,
			&dirs.place(),
			Duration::from_secs(5),
			&mut shutdown,
			&mut |step| steps.push(step),
		)
		.await
		.unwrap();
		assert_eq!(
			ran.finish,
			Finish::LostSession("expected session expected but the harness reported unexpected".into())
		);
		assert!(steps.is_empty(), "the Rooms card received steps from the other session");
		assert_eq!(saved.as_deref(), (!resumed).then_some("expected"));
		assert!(!dirs.groups.join(dirs.place().whose.record()).exists());
	}
}

#[tokio::test]
async fn a_shared_resume_withholds_work_until_the_provider_confirms_the_session() {
	let dirs = Dirs::new("bot-runner-unconfirmed-resume");
	for (program, shared, confirmed) in [
		("printf 'F:done\n'", true, false),
		("printf 'S:invalid id\nT:working\nF:done\n'", true, false),
		("printf 'S:expected\nT:working\nF:done\n'", true, true),
		("printf 'T:working\nF:done\n'", false, true),
	] {
		let harness = Script(program);
		let mut invocation = harness.invocation(&dummy_turn(&dirs.work));
		invocation.resume = Some("expected".into());
		let told = silent().confirming_resume(shared);
		let mut steps = Vec::new();
		let (_keep, mut shutdown) = watch::channel(false);
		let ran = run(
			&harness,
			invocation,
			told,
			&dirs.place(),
			Duration::from_secs(5),
			&mut shutdown,
			&mut |step| steps.push(step),
		)
		.await
		.unwrap();
		if confirmed {
			assert_eq!(ran.finish, Finish::Answered("done".into()), "{program}");
			assert_eq!(steps.len(), 1, "{program}");
		} else {
			assert!(matches!(ran.finish, Finish::LostSession(_)), "{program}");
			assert!(steps.is_empty(), "{program}");
			assert!(ran.session.is_none(), "{program}");
		}
	}
}
