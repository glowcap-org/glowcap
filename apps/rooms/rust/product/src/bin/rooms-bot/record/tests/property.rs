//! A record fed anything never panics, and a session that applies the changes
//! it handed out, in order, reaches the state the record holds.
use super::*;
use crate::bot::harness::{self, Edit, Signal, Tool};
use rooms_application::live::transcript::{Item, ItemState, MAX_BODY_BYTES};
use std::path::Path;

/// A small deterministic generator, so a failing seed reproduces.
struct Rng(u64);

impl Rng {
	fn next(&mut self) -> u64 {
		self.0 ^= self.0 << 13;
		self.0 ^= self.0 >> 7;
		self.0 ^= self.0 << 17;
		self.0
	}
	fn below(&mut self, n: usize) -> usize {
		(self.next() % n as u64) as usize
	}
	fn pick<'a>(&mut self, from: &[&'a str]) -> &'a str {
		from[self.below(from.len())]
	}
	fn text(&mut self) -> String {
		const PIECES: &[&str] = &[
			"a",
			"word ",
			"\n",
			"é",
			"\u{202e}",
			"\t",
			"{\"x\":1}",
			"/work/a.rs",
			"/bot/m",
			"  ",
			"日本",
			"[[no reply]]",
			"[[no",
			" reply]]",
		];
		let mut text = String::new();
		for _ in 0..self.below(12) {
			text.push_str(self.pick(PIECES));
		}
		if self.below(40) == 0 {
			text.push_str(&"z".repeat(MAX_BODY_BYTES / 2 + self.below(MAX_BODY_BYTES)));
		}
		text
	}
	fn key(&mut self) -> String {
		match self.below(12) {
			0 => "k".repeat(200),
			n => format!("k{}", n % 6),
		}
	}
	fn within(&mut self) -> Option<String> {
		(self.below(4) == 0).then(|| self.pick(&["t", "u"]).to_owned())
	}
	fn tool(&mut self) -> Tool {
		match self.below(6) {
			0 => Tool::Read { path: self.text() },
			1 => Tool::Edit {
				path: self.pick(&["/work/a.rs", "/bot/m", "x\ny", "/etc/p"]).to_owned(),
				edit: if self.below(2) == 0 {
					Edit::Replace {
						old: self.text(),
						new: self.text(),
					}
				} else {
					Edit::Write { content: self.text() }
				},
			},
			2 => Tool::Search { pattern: self.text() },
			3 => Tool::Run { command: self.text() },
			4 => Tool::Fetch { target: self.text() },
			_ => Tool::Other {
				name: self.text(),
				input: self.text(),
			},
		}
	}
	fn act(&mut self) -> Act {
		match self.below(7) {
			0 if self.below(4) == 0 => Act::Prose(
				self.pick(&["[[no reply]]", " [[no reply]]\n", "[[no", "reply]]"])
					.to_owned(),
			),
			0 | 1 => Act::Prose(self.text()),
			2 => Act::Reasoning(self.text()),
			3 => Act::Begin {
				key: self.key(),
				tool: self.tool(),
			},
			4 => Act::End {
				key: self.key(),
				failed: self.below(2) == 0,
				result: self.text(),
				cut: false,
			},
			5 => {
				let count = if self.below(8) == 0 { 70 } else { self.below(5) };
				let states = [ItemState::Pending, ItemState::Active, ItemState::Done];
				let items = (0..count)
					.map(|_| Item {
						text: self.text(),
						state: states[self.below(3)],
					})
					.collect();
				Act::Plan {
					key: Some(self.key()),
					items,
				}
			}
			_ => Act::Raw {
				name: self.text(),
				line: self.text(),
			},
		}
	}
	fn bytes(&mut self) -> String {
		const LINES: &[&str] = &[
			r#"{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}]}}"#,
			r#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"k1","name":"Bash","input":{"command":"ls"}}]}}"#,
			r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"k1","content":"ok","is_error":false}]}}"#,
			r#"{"type":"assistant","parent_tool_use_id":"k1","message":{"content":[{"type":"thinking","thinking":"hm"}]}}"#,
			r#"{"type":"result","subtype":"success","is_error":false,"result":"done"}"#,
		];
		match self.below(3) {
			0 => self.pick(LINES).to_owned(),
			1 => (0..self.below(80)).map(|_| char::from(self.next() as u8)).collect(),
			_ => {
				let line = self.pick(LINES);
				line.chars().take(self.below(line.len())).collect()
			}
		}
	}
}

fn run(seed: u64) {
	let claude = harness::lookup("claude", Path::new("/glowcap")).unwrap();
	let mut rng = Rng(seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1);
	let mut record = record();
	let mut handed = Vec::new();
	let mut at = 0u64;
	for _ in 0..80 {
		at += 1 + rng.below(50) as u64;
		match rng.below(14) {
			0 => record.notice(&rng.text(), at),
			1 => handed.extend(record.take()),
			2 if rng.below(8) == 0 => {
				let endings = [Ending::Done, Ending::Stopped, Ending::Failed, Ending::Lost];
				record.close(endings[rng.below(4)], at);
			}
			3 => {
				for signal in claude.read(&rng.bytes()) {
					if let Signal::Step(step) = signal {
						record.step(step, claude.text_is_delta(), at);
					}
				}
			}
			_ => {
				let (within, delta) = (rng.within(), rng.below(2) == 0);
				record.step(Step::of(rng.act()).within(within.as_deref()), delta, at);
			}
		}
	}
	record.close(Ending::Done, at + 1);
	handed.extend(record.take());
	assert_eq!(replayed(&handed), *record.transcript(), "seed {seed}");
	assert!(record.transcript().closed(), "seed {seed}");
	assert!(
		entries(&record).iter().all(|entry| entry.status.settled()),
		"seed {seed}"
	);
}

#[test]
fn any_steps_in_any_order_leave_the_state_a_session_reaches_from_the_handed_out_changes() {
	for seed in 1..=400 {
		run(seed);
	}
}
