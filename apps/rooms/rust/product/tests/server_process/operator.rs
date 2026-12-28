//! The installed server must reset more authorities than fit in its writer
//! queue, and answer session retirement only after its inventory has retired.
use super::*;
use glowcap::{Argument, ConnectOptions, PendingWork, Runtime, RuntimeConfig};
use rooms_application::server::document::{Document, FILE};

#[tokio::test]
async fn rooms_server_service_operator_reset_exceeds_writer_capacity() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), scenario()).await;
}

async fn runtime() -> Runtime {
	Runtime::open(RuntimeConfig::providers([glowcap::tcp::provider(
		glowcap::tcp::Config {
			profiles: glowcap::tcp::Profiles::TCP,
			..Default::default()
		},
	)]))
	.await
	.unwrap()
}

fn top(answer: Argument) -> Vec<Argument> {
	let Argument::List(cells) = answer else {
		panic!("a list answer")
	};
	cells
}

async fn scenario() {
	const LINKS: usize = 300;
	let temp = Scratch::create("operator-pressure");
	let mut fixture = serde_json::to_value(Document::fresh([31; 32], [32; 32])).unwrap();
	fixture["linkedRooms"] = serde_json::json!((0..LINKS).map(|i| format!("garden-{i:03}")).collect::<Vec<_>>());
	let document = Document::decode(&fixture.to_string()).unwrap();
	std::fs::write(temp.join(FILE), document.encode().unwrap()).unwrap();
	let start = || {
		let mut process = Process::new(
			command()
				.arg(format!("--state={}", temp.display()))
				.args(["--transport=tcp", "--capabilities=operator"])
				.stdout(Stdio::piped())
				.stderr(Stdio::piped())
				.spawn()
				.unwrap(),
			"directory",
		);
		let block = stderr_until(&mut process, "rooms: ready");
		let locator = block
			.lines()
			.find_map(|line| line.trim().strip_prefix("locator     "))
			.unwrap();
		let operator = block
			.lines()
			.find_map(|line| line.strip_prefix("ROOMS-OPERATOR "))
			.unwrap()
			.to_owned();
		let recipe = glowcap::parse_sturdyref(&operator, glowcap::CaptpVersion::V1_0).unwrap();
		assert_eq!(recipe.locator, glowcap::parse_locator(locator).unwrap());
		(process, recipe.locator, String::from_utf8(recipe.swissnum).unwrap())
	};
	let (mut process, locator, token) = start();
	let client = runtime().await;
	let session = client.connect(&locator, ConnectOptions::default()).await.unwrap();
	let operator = session.fetch(&token).await.unwrap();
	// Page totals prove the fixture is present without materializing every row.
	let args = ["links".into(), "".into(), Argument::Integer(1)];
	let before = top(session.send(&operator, "operatorSnapshot", &args).await.unwrap());
	assert_eq!(before.last().unwrap().as_i64(), Some(LINKS as i64));
	session
		.send(&operator, "resetOperatorScope", &["links".into()])
		.await
		.unwrap();
	let after = top(session.send(&operator, "operatorSnapshot", &args).await.unwrap());
	assert_eq!(after.last().unwrap().as_i64(), Some(0));
	let kept = Document::decode(&std::fs::read_to_string(temp.join(FILE)).unwrap()).unwrap();
	assert!(kept.linked_rooms.as_slice().is_empty());
	// A plain name whose link is down holds no place in the registry.
	assert!(kept.revoked_rooms.as_slice().is_empty());
	assert!(kept.fresh_generation.is_some());

	// Separate Hosts give separate sessions; each has called the directory
	// before the operator captures its inventory.
	let mut members = Vec::new();
	for _ in 0..8 {
		let member = runtime().await;
		let seat = member.connect(&locator, ConnectOptions::default()).await.unwrap();
		let directory = seat.fetch(rooms_application::directory::NAME).await.unwrap();
		seat.send(&directory, "list", &[]).await.unwrap();
		members.push((member, seat));
	}
	let retired = top(session
		.send(
			&operator,
			"operatorRetireMatching",
			&["sessions".into(), "".into(), Argument::Integer(256)],
		)
		.await
		.unwrap());
	assert_eq!(retired[0].as_i64(), Some(8));
	assert_eq!(retired[1].as_i64(), Some(0)); // the calling operator is outside the sweep
	for (member, _) in members {
		member.close(PendingWork::Cancel).await.unwrap();
	}
	session.close(PendingWork::Cancel).await.unwrap();
	process.signal("-TERM");
	let (mut process, locator, restarted_token) = start();
	assert_eq!(token, restarted_token);
	let session = client.connect(&locator, ConnectOptions::default()).await.unwrap();
	let operator = session.fetch(&token).await.unwrap();
	let after = top(session.send(&operator, "operatorSnapshot", &args).await.unwrap());
	assert_eq!(after.last().unwrap().as_i64(), Some(0));
	session.close(PendingWork::Cancel).await.unwrap();
	client.close(PendingWork::Cancel).await.unwrap();
	process.signal("-TERM");
}
