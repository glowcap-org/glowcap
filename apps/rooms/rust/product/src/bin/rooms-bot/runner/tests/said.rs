//! What is said to a harness that reads its prompt alone, which the runner
//! refuses from the start.
use super::*;

#[tokio::test]
async fn a_harness_that_reads_its_prompt_alone_refuses_what_is_said_from_the_start() {
	let dirs = Dirs::new("bot-runner-unsaid");
	let harness = Script("echo T:one; echo F:one");
	let invocation = harness.invocation(&dummy_turn(&dirs.work));
	let (_keep, mut shutdown) = watch::channel(false);
	let (say, said) = mpsc::channel::<String>(4);
	let mut refused = None;
	let ran = run(
		&harness,
		invocation,
		Told::new(said, None),
		&dirs.place(),
		Duration::from_secs(20),
		&mut shutdown,
		&mut |_| refused = Some(say.is_closed()),
	)
	.await
	.unwrap();
	assert_eq!(ran.finish, Finish::Answered("one".into()));
	assert_eq!(refused, Some(true));
}
