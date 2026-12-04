//! A retained terminal update as independent views read the production
//! follower table. Fixture construction and admission are outside the window.
use rooms_application::live::{
	Controls, Depth, Detail, Follow, Live, Sent, Share, Snapshot, Step,
	followed::Told,
	following::{Effects, Following, Handles, Wanted},
	kind::KINDS,
	terminal::{Change, Size, Terminal},
	wire::PAGE_BYTES,
};
use std::{hint::black_box, time::Instant};

struct Local;
impl Handles for Local {
	type Reference = ();
	type Asking = ();
	type Reached = ();
	type Wake = ();
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
	let mut arguments = std::env::args().skip(1);
	let views: usize = arguments.next().map(|count| count.parse()).transpose()?.unwrap_or(32);
	let repeats: u64 = arguments.next().map(|count| count.parse()).transpose()?.unwrap_or(48);
	if !(1..=64).contains(&views) || !(1..=10_000).contains(&repeats) || arguments.next().is_some() {
		return Err("live_fanout accepts 1–64 views and 1–10000 revisions".into());
	}
	let mut terminal = Terminal::new("Build output".into(), "cargo test".into(), Size::DEFAULT, None)?;
	let line = b"test rooms::session::managed_activity ... ok\r\n";
	let payload = line.repeat(16 * 1024 / line.len());
	for _ in 0..4 {
		terminal.apply(Change::Write(payload.clone()))?;
	}
	let sent = Sent::Snapshot(Snapshot {
		revision: 1,
		state: terminal.shown(&Follow {
			share: Share {
				detail: Detail::Full,
				controls: Controls::none(),
			},
			depth: Depth::Whole,
		}),
	});
	let encoded = sent.encode()?;
	let mut table = Following::<Local>::new(KINDS.to_vec());
	let mut effects = Effects::default();
	let request = Wanted::new("terminal", "ocapn://benchmark.tcp-testing-only/s/terminal", "whole")?;
	let mut attempt = None;
	let (id, ()) = table.want(request.clone(), |new, _| attempt = Some(new), &mut effects)?;
	let attempt = attempt.ok_or("initial view did not reach the host")?;
	for _ in 1..views {
		let (joined, ()) = table.want(request.clone(), |_, _| (), &mut effects)?;
		assert_eq!(id, joined);
	}
	table
		.reached(attempt, ())
		.map_err(|()| "benchmark follow disappeared")?;
	table.answered(attempt, Some("terminal"), &mut effects);
	let packets = encoded.chunks(PAGE_BYTES);
	let count = packets.len();
	for (at, page) in packets.enumerate() {
		let told = Told::Send {
			page,
			last: at + 1 == count,
			beside: Vec::new(),
		};
		table.told(attempt, Ok::<_, String>(told), &mut effects)?;
	}
	let before = Instant::now();
	let mut bytes = 0;
	for revision in 2..(repeats + 2) {
		let columns = 80 + (revision % 2) as u16;
		let step = Sent::<Terminal>::Step(Step {
			revision,
			changes: vec![Change::Resize(Size { columns, rows: 24 })],
		});
		let page = step.encode()?;
		table.told(
			attempt,
			Ok::<_, String>(Told::Send {
				page: &page,
				last: true,
				beside: Vec::new(),
			}),
			&mut effects,
		)?;
		effects.woke.clear();
		for _ in 0..views {
			let value = black_box(table.view(id)?.copy.ok_or("view lost its terminal")?);
			assert_eq!(value.revision, revision);
			bytes += black_box(value.state.len());
		}
	}
	println!(
		"views={views} repeats={repeats} bytes={bytes} ns={}",
		before.elapsed().as_nanos()
	);
	Ok(())
}
