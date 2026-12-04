//! How what is typed waits for a command's terminal and reaches it.
use super::*;
use crate::bot::background::{End, process::Terminal};
use rooms_application::live::terminal::Size;
use rooms_testing::scratch::Scratch;

#[test]
fn a_full_queue_refuses_until_a_call_is_taken_and_a_closed_one_refuses_for_good() {
	let (keys, mut queue) = queue();
	for key in (b'a'..).take(MAX_TYPED) {
		assert_eq!(keys.send(&[key]), Ok(()));
	}
	assert_eq!(keys.send(b"z"), Err(UNTAKEN));
	assert_eq!(queue.0.try_recv().unwrap(), b"a");
	assert_eq!(keys.send(b"z"), Ok(()), "a call the terminal took frees its place");
	drop(queue);
	assert_eq!(keys.send(b"y"), Err(UNREAD));
}

/// A command that reads nothing for a while is typed far more than its
/// terminal holds, so writes wait and take part of a call. Every byte still
/// arrives once, in order.
#[tokio::test]
async fn typing_past_what_the_terminal_holds_arrives_whole_and_in_order() {
	let root = Scratch::create("bot-background-typing-backlog");
	let (mut process, output, input) = Terminal::open(Size::DEFAULT)
		.unwrap()
		.start(
			"stty -echo; echo ready; sleep 1; exec cat > typed.txt",
			&root,
			&root,
			"background-0",
		)
		.unwrap();
	let mut ready = [0; 16];
	let count = output.read(&mut ready).await.unwrap();
	assert_eq!(&ready[..count], b"ready\r\n");
	let lines: Vec<String> = (0..2400).map(|line| format!("{line:0>99}\r")).collect();
	let calls: Vec<Vec<u8>> = lines.chunks(40).map(|chunk| chunk.concat().into_bytes()).collect();
	assert!(calls.iter().all(|call| call.len() == 4000));
	let (keys, queue) = queue();
	let mut typed = queue.open(input);
	let mut sent = 0;
	let mut steps = 0;
	while sent < calls.len() {
		match keys.send(&calls[sent]) {
			Ok(()) => sent += 1,
			Err(refused) => {
				assert_eq!(refused, UNTAKEN);
				typed.step().await.unwrap();
				steps += 1;
			}
		}
	}
	while !typed.taking.is_empty() || !typed.queue.is_empty() {
		typed.step().await.unwrap();
	}
	assert!(steps > calls.len() / 2, "the queue filled while the command slept");
	keys.send(b"\x04").unwrap();
	while !typed.queue.is_empty() || !typed.taking.is_empty() {
		typed.step().await.unwrap();
	}
	process.exited().await.unwrap();
	assert_eq!(process.finish(false).await, End::Exited(0));
	let typed = std::fs::read_to_string(root.join("typed.txt")).unwrap();
	assert_eq!(typed, lines.concat().replace('\r', "\n"));
}
