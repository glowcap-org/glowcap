//! The MCP server's call queue: order, the wait bound, the queue bound, and
//! what a failed write or the end of input does to the calls in flight.
use super::*;
use std::{
	cell::{Cell, RefCell},
	rc::Rc,
	time::Duration,
};

/// A call that gives up its turn to the loop `yields` times, so the requests
/// behind it are read while it runs.
fn slow(result: &'static str, yields: usize) -> Reply {
	Box::pin(async move {
		for _ in 0..yields {
			tokio::task::yield_now().await;
		}
		result.to_owned()
	})
}

fn call_line(id: u64) -> Input {
	Input::Line(
		json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":"say","arguments":{}}})
			.to_string()
			.into_bytes(),
	)
}

fn cancel_line(id: u64) -> Input {
	Input::Line(
		json!({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":id}})
			.to_string()
			.into_bytes(),
	)
}

fn ping_line(id: u64) -> Input {
	Input::Line(
		json!({"jsonrpc":"2.0","id":id,"method":"ping"})
			.to_string()
			.into_bytes(),
	)
}

/// Pings that keep the client's input open while a call works, so the end of
/// input cannot answer the calls a test means the bounds to answer.
fn pings(first: u64) -> impl Iterator<Item = Input> {
	(first..first + 60).map(ping_line)
}

/// A call a stub started: its id and the generation it acted for.
type Started = (u64, Option<String>);

/// What a test pump saw: each call a stub started, in order, with the
/// generation it acted for, and a clock the stubs may move.
#[derive(Clone, Default)]
struct Stage {
	started: Rc<RefCell<Vec<Started>>>,
	finished: Rc<Cell<bool>>,
	elapsed: Rc<Cell<Duration>>,
	/// How far a stub moves the clock when it ends.
	advance: Duration,
	yields: usize,
	/// The call that ends only once its client curtails it.
	held_until_curtailed: Option<u64>,
	/// Each call as it ended, with whether its wait had been curtailed.
	ended: Rc<RefCell<Vec<(u64, bool)>>>,
}

impl Stage {
	fn start(&self, request: Value, listed: Option<String>, curtailed: act::Curtailed) -> Reply {
		let id = request["id"].as_u64().unwrap();
		self.started.borrow_mut().push((id, listed));
		let stage = self.clone();
		Box::pin(async move {
			for _ in 0..stage.yields {
				tokio::task::yield_now().await;
			}
			if stage.held_until_curtailed == Some(id) {
				curtailed.when().await;
			}
			stage.ended.borrow_mut().push((id, curtailed.at().is_some()));
			stage.elapsed.set(stage.elapsed.get() + stage.advance);
			stage.finished.set(true);
			rpc::result(&json!(id), json!({"ran": id}))
		})
	}

	async fn pump(
		&self,
		inputs: Vec<Input>,
		phase: &mut Phase,
		write: &mut dyn FnMut(&str) -> Result<(), Error>,
	) -> Result<(), Error> {
		let (send, mut recv) = mpsc::channel(inputs.len() + 1);
		for input in inputs {
			send.send(Ok(input)).await.unwrap();
		}
		drop(send);
		let base = Instant::now();
		let elapsed = self.elapsed.clone();
		pump(
			&mut recv,
			phase,
			&mut Calls::default(),
			Host {
				write,
				now: &move || base + elapsed.get(),
				start: &|request, listed, curtailed| self.start(request, listed, curtailed),
			},
		)
		.await
	}

	async fn replies(&self, inputs: Vec<Input>, phase: &mut Phase) -> Vec<Value> {
		let mut written = Vec::new();
		self.pump(inputs, phase, &mut |line| {
			written.push(serde_json::from_str::<Value>(line).unwrap());
			Ok(())
		})
		.await
		.unwrap();
		written
	}

	fn started_ids(&self) -> Vec<u64> {
		self.started.borrow().iter().map(|(id, _)| *id).collect()
	}
}

fn refused_busy(reply: &Value) -> bool {
	let text: Value = serde_json::from_str(reply["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
	reply["result"]["isError"] == true
		&& text["ok"] == false
		&& text["error"]["class"] == "busy"
		&& text["error"]["retry"] == "soon"
		&& text["error"]["message"].as_str().unwrap().contains("did not act")
}

fn ran(reply: &Value) -> bool {
	reply["result"]["ran"].is_u64()
}

#[tokio::test]
async fn calls_that_arrive_together_each_run_in_arrival_order_for_the_generation_they_arrived_in() {
	let stage = Stage {
		yields: 1,
		..Stage::default()
	};
	let mut phase = Phase::Ready {
		stamp: None,
		listed: Some("g1".into()),
	};
	let inputs = [call_line(1), call_line(2), call_line(3)]
		.into_iter()
		.chain(pings(10))
		.collect();
	let written = stage.replies(inputs, &mut phase).await;
	let results: Vec<_> = written
		.iter()
		.filter(|reply| ran(reply))
		.map(|reply| reply["id"].clone())
		.collect();
	assert_eq!(results, [1, 2, 3]);
	let generation = Some("g1".to_owned());
	assert_eq!(
		*stage.started.borrow(),
		[(1, generation.clone()), (2, generation.clone()), (3, generation)]
	);
}

#[tokio::test]
async fn a_queued_call_past_its_wait_bound_is_refused_busy_and_never_runs() {
	let stage = Stage {
		yields: 2,
		advance: CALL_WAIT_LIMIT + Duration::from_secs(1),
		..Stage::default()
	};
	let inputs = [call_line(1), call_line(2)].into_iter().chain(pings(10)).collect();
	let written = stage.replies(inputs, &mut Phase::ready()).await;
	let reply = |id: u64| written.iter().find(|reply| reply["id"] == id).unwrap();
	assert!(ran(reply(1)));
	assert!(refused_busy(reply(2)), "{written:?}");
	assert_eq!(stage.started_ids(), [1]);
}

#[tokio::test]
async fn a_call_that_waited_exactly_the_bound_still_runs() {
	let stage = Stage {
		yields: 2,
		advance: CALL_WAIT_LIMIT,
		..Stage::default()
	};
	let inputs = [call_line(1), call_line(2)].into_iter().chain(pings(10)).collect();
	let written = stage.replies(inputs, &mut Phase::ready()).await;
	assert_eq!(stage.started_ids(), [1, 2], "{written:?}");
}

#[tokio::test]
async fn a_cancelled_waiting_call_never_starts_and_gets_no_reply() {
	let stage = Stage {
		yields: 5,
		..Stage::default()
	};
	let inputs = [call_line(1), call_line(2), call_line(3), cancel_line(2)]
		.into_iter()
		.chain(pings(10))
		.collect();
	let written = stage.replies(inputs, &mut Phase::ready()).await;
	let ids: Vec<_> = written
		.iter()
		.filter(|reply| ran(reply))
		.map(|reply| reply["id"].as_u64().unwrap())
		.collect();
	assert_eq!(ids, [1, 3], "{written:?}");
	assert!(written.iter().all(|reply| reply["id"] != 2), "{written:?}");
	assert_eq!(stage.started_ids(), [1, 3]);
}

#[tokio::test]
async fn cancelling_the_running_call_ends_its_wait_and_it_still_answers() {
	let stage = Stage {
		yields: 5,
		held_until_curtailed: Some(1),
		..Stage::default()
	};
	let inputs = [call_line(1), call_line(2), cancel_line(1), cancel_line(99)]
		.into_iter()
		.chain(pings(10))
		.collect();
	let written = tokio::time::timeout(Duration::from_secs(5), stage.replies(inputs, &mut Phase::ready()))
		.await
		.expect("the cancelled call ends its wait, so the pump finishes");
	let ids: Vec<_> = written
		.iter()
		.filter(|reply| ran(reply))
		.map(|reply| reply["id"].as_u64().unwrap())
		.collect();
	assert_eq!(
		ids,
		[1, 2],
		"call 1 answers, then call 2 starts and answers: {written:?}"
	);
	assert!(
		written.iter().all(|reply| reply["id"] != 99),
		"nothing answers for the unknown id: {written:?}"
	);
	assert_eq!(
		*stage.ended.borrow(),
		[(1, true), (2, false)],
		"only the cancelled call was curtailed"
	);
}

#[tokio::test]
async fn a_call_to_a_full_queue_is_refused_busy() {
	let stage = Stage {
		yields: 100,
		..Stage::default()
	};
	let over = MAX_WAITING_CALLS as u64 + 2;
	let inputs = (1..=over).map(call_line).collect();
	let written = stage.replies(inputs, &mut Phase::ready()).await;
	assert_eq!(written[0]["id"], over, "the refusal is written when the call arrives");
	assert!(refused_busy(&written[0]));
	assert_eq!(stage.started_ids(), [1]);
}

#[tokio::test]
async fn input_that_ends_writes_the_running_result_then_refuses_each_queued_call_in_order() {
	let stage = Stage {
		yields: 50,
		..Stage::default()
	};
	let inputs = vec![call_line(1), call_line(2), call_line(3)];
	let written = stage.replies(inputs, &mut Phase::ready()).await;
	let ids: Vec<_> = written.iter().map(|reply| reply["id"].as_u64().unwrap()).collect();
	assert_eq!(ids, [1, 2, 3]);
	assert!(ran(&written[0]));
	assert!(refused_busy(&written[1]) && refused_busy(&written[2]), "{written:?}");
	assert_eq!(stage.started_ids(), [1]);
}

#[tokio::test]
async fn a_failed_write_lets_the_running_call_finish_and_starts_no_queued_call() {
	let stage = Stage {
		yields: 20,
		..Stage::default()
	};
	let ended = stage
		.pump(
			vec![call_line(1), call_line(2), ping_line(3)],
			&mut Phase::ready(),
			&mut |_| Err(Error::io("writing to the MCP client")(io::Error::other("closed"))),
		)
		.await;
	assert!(matches!(ended, Err(Error::Io { .. })), "{ended:?}");
	assert!(stage.finished.get(), "the call ran to its end");
	assert_eq!(stage.started_ids(), [1], "no queued call started");
}

#[tokio::test]
async fn a_reader_failure_still_writes_the_running_calls_result() {
	let (send, mut recv) = mpsc::channel(1);
	send.send(Err(io::Error::new(io::ErrorKind::InvalidData, "broken input")))
		.await
		.unwrap();
	let mut written = Vec::new();
	let mut calls = Calls {
		running: Some(Call {
			id: json!(1),
			curtail: act::curtailing().0,
			reply: slow("result", 3),
		}),
		waiting: VecDeque::new(),
	};
	let ended = pump(
		&mut recv,
		&mut Phase::ready(),
		&mut calls,
		Host {
			write: &mut |line| {
				written.push(line.to_owned());
				Ok(())
			},
			now: &Instant::now,
			start: &|_, _, _| unreachable!("no call waits"),
		},
	)
	.await;
	assert!(ended.is_err());
	assert_eq!(written, ["result"]);
}

#[tokio::test]
async fn an_oversized_line_gets_a_parse_error_and_the_next_request_is_answered() {
	let (send, mut recv) = mpsc::channel(4);
	send.send(Ok(Input::Oversized)).await.unwrap();
	send.send(Ok(ping_line(1))).await.unwrap();
	drop(send);
	let mut written = Vec::new();
	let stage = Stage::default();
	pump(
		&mut recv,
		&mut Phase::ready(),
		&mut Calls::default(),
		Host {
			write: &mut |line| {
				written.push(serde_json::from_str::<Value>(line).unwrap());
				Ok(())
			},
			now: &Instant::now,
			start: &|request, listed, curtailed| stage.start(request, listed, curtailed),
		},
	)
	.await
	.unwrap();
	assert_eq!(written[0]["error"]["code"], rpc::PARSE_ERROR);
	assert_eq!(written[0]["id"], Value::Null);
	assert_eq!(written[1]["id"], 1);
	assert!(written[1].get("result").is_some());
}
