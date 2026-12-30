//! A log kept in the pages of a content graph keeps a window in a full
//! store. A page it drops leaves in that commit, and a call that writes a
//! page and drops one is accepted.
use super::*;

const LINE: Schema = Schema {
	id: 8,
	version: 1,
	max_payload: 2 * 1024,
	max_edges: 1,
};
const LOG: Schema = Schema {
	id: 9,
	version: 1,
	max_payload: 16,
	max_edges: 16,
};
const PAGES: usize = 8;

struct Log;
impl Content for Log {
	fn requirement(&self, input: super::Invocation<'_>) -> Result<Requirement> {
		Requirement::new(&[if input.verb == "count" { 10 } else { 20 }], &[])
	}
	fn references(&self, _: super::Invocation<'_>) -> Result<Vec<ReferenceRequest>> {
		Ok(Vec::new())
	}
	fn dependent_requirement(&self, _: super::Invocation<'_>) -> Result<Requirement> {
		Err(invalid("a log has no dependent method"))
	}
	fn invoke(&self, call: &mut Call<'_>, input: super::Invocation<'_>) -> Result<Argument> {
		let pages = input.graph.ok_or_else(|| invalid("a log is a graph"))?;
		let line = input.args.first().and_then(Argument::as_bytes);
		let kept = pages
			.iter()
			.skip(usize::from(input.verb != "append"))
			.map(GraphPage::Keep);
		let next: Vec<_> = match (input.verb, line) {
			("count", _) => return Ok(Argument::Integer(pages.len() as i64)),
			("drop", _) => kept.collect(),
			("append" | "slide", Some(payload)) => kept
				.chain([GraphPage::Write {
					schema: PageSchema {
						id: LINE.id,
						version: LINE.version,
					},
					payload,
					fields: &[],
				}])
				.collect(),
			_ => return Err(invalid("unknown method")),
		};
		call.replace_graph(input.payload, &next)?;
		Ok(Argument::Integer(next.len() as i64))
	}
}

fn log() -> Registration {
	let method = |verb: &str, retry| Method {
		verb: verb.to_owned(),
		retry,
	};
	Registration {
		graph: Some(Graph {
			schemas: vec![PageSchema {
				id: LINE.id,
				version: LINE.version,
			}],
			requirement_verbs: Vec::new(),
			max_pages: PAGES,
			max_payload_bytes: PAGES * LINE.max_payload + LOG.max_payload,
			// Each page's link from the root and its own link back, and the root's.
			max_edges: 2 * PAGES + 1,
		}),
		schema: LOG.id,
		version: LOG.version,
		methods: vec![
			method("count", Retry::ReadOnly),
			method("drop", Retry::Idempotent),
			method("append", Retry::Receipt),
			method("slide", Retry::Receipt),
		],
		content: Box::new(Log),
	}
}

#[tokio::test]
async fn a_log_in_a_full_store_keeps_its_window() {
	tokio::task::LocalSet::new()
		.run_until(async {
			tokio::time::timeout(CAPTP_BUDGET, async {
				let policy = dependencies::descriptor();
				let mut store = Store::open(
					Volatile {
						identity: [3; 16],
						capacity_bytes: 8 * 1024 * 1024,
					},
					&[LOG, LINE],
					Limits::default(),
				)
				.unwrap();
				let resource = store.create_resource(&policy, LOG, 1, b"", 0).unwrap();
				let host = Host::from_seed([8; 32]).unwrap();
				let mut attachment = store.attach(&host, vec![log()]).unwrap();
				let (use_ref, control) = attachment.restore(resource).await.unwrap();
				let pair = vec![Argument::Reference(use_ref), Argument::Reference(control)];
				host.publish("resource", move || {
					let pair = pair.clone();
					Box::new(move |_, _| Ok(Argument::List(pair.clone())))
				})
				.unwrap();
				let (client, server, runtime, serving) = connect(&host).await;
				let catalog = client.fetch("resource").await.unwrap();
				let opened = client.send(&catalog, "open", &[]).await.unwrap();
				let root = Ref::try_from(&opened.as_list().unwrap()[0]).unwrap();
				let line = vec![7u8; LINE.max_payload];
				let write = |verb: &'static str, sequence: i64| {
					let request = [
						Argument::Integer(sequence),
						Argument::String(verb.to_owned()),
						Argument::Bytes(line.clone()),
					];
					let (client, root) = (&client, &root);
					async move { client.send(root, "mutate", &request).await }
				};
				let append = |sequence: i64| write("append", sequence);
				for sequence in 1..=6 {
					append(sequence).await.unwrap();
				}
				// The store is sized so what it holds is past its soft limit.
				let held = store.size().unwrap().unwrap().used;
				store.resize((held + held / 4) as usize).unwrap();
				assert!(append(7).await.is_err(), "a full store took a page");
				client
					.send(&root, "drop", &[])
					.await
					.expect("a full store drops a page");
				let count = client.send(&root, "count", &[]).await.unwrap();
				assert!(matches!(count, Argument::Integer(5)), "{count:?}");
				// The dropped page left in the drop's own commit, with no
				// collection, so the store holds less than it did.
				assert!(store.size().unwrap().unwrap().used < held);
				// The refused append committed nothing, so its sequence is
				// still the next, and a store with room takes it.
				store.resize(8 * 1024 * 1024).unwrap();
				append(7).await.expect("a store with room takes a page");
				// Enough calls that the receipts and the change history each
				// hold all they keep, so each call from here pushes one out.
				for sequence in 8..=48 {
					write("slide", sequence).await.unwrap();
				}
				let held = store.size().unwrap().unwrap().used;
				store.resize((held + held / 4) as usize).unwrap();
				// A call that writes a page and drops one holds no more, so
				// the full store takes every one of them. Were a call to
				// leave anything behind, these would outgrow the room left.
				for sequence in 49..=304 {
					let taken = write("slide", sequence).await;
					let size = store.size().unwrap().unwrap();
					assert!(taken.is_ok(), "slide {sequence} in {size:?}: {taken:?}");
				}
				drop(root);
				host.close(PendingWork::Cancel).await.unwrap();
				attachment.close().await.unwrap();
				drop(server);
				runtime.close(PendingWork::Cancel).await.unwrap();
				serving.await.unwrap().map(drop).unwrap_or_else(drop);
				store.close().unwrap();
			})
			.await
			.expect("a windowed log has a finite budget");
		})
		.await;
}
