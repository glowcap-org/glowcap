//! A direct conversation whose opening has an unknown outcome waits for the
//! person, and their retry reaches that one conversation through the
//! workspace verb the page calls.
use super::*;
use rooms_application::content::session::workspace;
use rooms_glowcap::client::workspace::Workspace;
use tokio::sync::watch;

type Report = (usize, Vec<(managed::MembershipTarget, rooms_runtime::Error)>);

/// The peer loses the opening after it arrived, twice. The first loss waits
/// for the person's retry, the retry ends unknown again and is shown under
/// way and then failed, and a second retry opens the conversation. A retry
/// with nothing to retry is still answered with a report. `breaks` counts the
/// coming openings the peer loses, and `openings` the ones that reached it.
pub(super) async fn run(
	host: &Host,
	owner: &managed::Session<Platform>,
	source: &Ref,
	breaks: &Cell<usize>,
	openings: &Cell<usize>,
) {
	let workspace = Workspace::local(host.clone(), Platform::default(), source.clone());
	let intent = workspace.snapshot().await.unwrap().intent;
	let workspace::Conversation::Direct(row) = &intent.conversations.as_slice()[0] else {
		unreachable!()
	};
	let id = row.id.text().as_str().unwrap().to_owned();
	let target = managed::MembershipTarget::Direct(id.as_str().into());
	let prior = openings.get();
	breaks.set(2);
	let (reports, mut reported) = watch::channel::<Report>((0, Vec::new()));
	let history = std::rc::Rc::new(std::cell::RefCell::new(Vec::<Report>::new()));
	let heard = history.clone();
	let mut activity = owner
		.supervise_workspace(
			source,
			"ocapn://member.id",
			realization::Entropy::seeded(610),
			managed::MembershipKinds {
				discovery: false,
				directories: false,
				rooms: false,
				directs: true,
			},
			|_| Box::new(|_| Ok(Argument::Void)),
			move |report| {
				let report = report.expect("workspace activity admission");
				heard.borrow_mut().push((report.ready, report.failures.clone()));
				reports.send_replace((report.ready, report.failures.clone()));
			},
		)
		.unwrap();
	let uncertain = |failures: &[(managed::MembershipTarget, rooms_runtime::Error)]| {
		failures
			.iter()
			.any(|(failed, error)| failed == &target && error.to_string().contains("direct-uncertain"))
	};
	settled(&mut reported, |(ready, failures)| *ready == 0 && uncertain(failures)).await;
	assert_eq!(openings.get(), prior + 1, "the lost opening reached the peer");
	assert!(
		environment::stays_still(|| openings.get() != prior + 1).await,
		"nothing opens the conversation again but the person's retry"
	);
	// The retry ends unknown again, and the report shows it under way before
	// the fresh failure, so the page offers the press again.
	history.borrow_mut().clear();
	workspace.retry_membership(&id).await.unwrap();
	let shown = environment::within(5_000, async {
		loop {
			let reports = history.borrow().clone();
			if let Some(under_way) = reports.iter().position(|(_, failures)| !uncertain(failures))
				&& reports[under_way..].iter().any(|(_, failures)| uncertain(failures))
			{
				return;
			}
			environment::yield_turn().await;
		}
	})
	.await;
	assert!(
		shown.is_some(),
		"the retry did not show the opening under way and then its fresh failure: {:?}",
		history.borrow()
	);
	assert_eq!(openings.get(), prior + 2);
	workspace.retry_membership(&id).await.unwrap();
	settled(&mut reported, |(ready, failures)| *ready == 1 && failures.is_empty()).await;
	assert_eq!(openings.get(), prior + 3);
	// The open conversation has nothing to retry. The session still answers
	// with a report, so a page that pressed hears back.
	history.borrow_mut().clear();
	workspace.retry_membership(&id).await.unwrap();
	assert!(
		environment::within(5_000, async {
			while history.borrow().is_empty() {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"a retry with nothing to retry was never answered"
	);
	assert_eq!(openings.get(), prior + 3);
	activity.close().await.unwrap();
}

async fn settled(reported: &mut watch::Receiver<Report>, done: impl Fn(&Report) -> bool) {
	let found = environment::within(5_000, async {
		loop {
			if done(&reported.borrow_and_update()) {
				return;
			}
			reported.changed().await.unwrap();
		}
	})
	.await;
	assert!(
		found.is_some(),
		"the conversation did not settle: {:?}",
		reported.borrow()
	);
}
