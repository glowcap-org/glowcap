//! Payload codecs preserve typed fields and refuse mismatched page inputs.
use super::{Directory, References, Room, Source, custody, fixture, key, nz, workspace};
use rooms_application::{
	content::session::records,
	fields::{List, Text},
};
mod bridge;
mod outgoing;

fn restored(page: &records::Page<'_, References>) -> records::RestoredPage<References> {
	use custody::{Held, Retained, RetainedField};
	let fields = page
		.fields
		.iter()
		.map(|field| match field {
			Retained::SessionAccess(field) => RetainedField::SessionAccess(Held {
				key: field.key,
				reference: Source(field.reference.0),
			}),
			Retained::RoomAccess(field) => RetainedField::RoomAccess(Held {
				key: field.key,
				reference: Room(field.reference.0),
			}),
			Retained::DirectoryAccess(field) => RetainedField::DirectoryAccess(Held {
				key: field.key,
				reference: Directory,
			}),
			Retained::Line(field) => RetainedField::Line(Held {
				key: field.key,
				reference: (),
			}),
			Retained::SourceBlob(field) => RetainedField::SourceBlob(Held {
				key: field.key,
				reference: (),
			}),
			_ => panic!("fixture only restores its declared roles"),
		})
		.collect();
	records::RestoredPage {
		payload: page.payload.clone(),
		fields,
	}
}
/// Receipt and custody commits re-encode an unchanged intent to its stored
/// bytes, across pages, so only a write that changes the intent advances the
/// fence a prepared gesture is judged by.
fn fence<C>(mut record: workspace::Record<References, C>, stored: &[&[u8]]) {
	assert_eq!(record.fence, records::Fence::default());
	let unchanged = records::encode_replacement(&mut record, stored, 7).unwrap().workspace;
	assert_eq!(unchanged.iter().map(Vec::as_slice).collect::<Vec<_>>(), stored);
	assert!(
		record.fence.admits(1, 7),
		"a receipt commit leaves an older gesture current"
	);
	record.intent.keep_history.toggle();
	let changed = records::encode_replacement(&mut record, stored, 7).unwrap().workspace;
	assert!(
		!record.fence.admits(7, 8),
		"a gesture prepared before the change is stale"
	);
	assert!(record.fence.admits(8, 8));
	assert!(!record.fence.admits(9, 8), "a base from the future is stale");
	let pages: Vec<_> = changed.iter().map(Vec::as_slice).collect();
	assert_eq!(
		records::decode_workspace(&pages).unwrap(),
		(record.intent, record.fence)
	);
}
pub fn run() {
	outgoing::run();
	bridge::run();
	terminal_refusals();
	earlier_receipt_form();
	let mut custody = custody::Custody::<References>::default();
	custody
		.insert_directory_access(custody::Held {
			key: key(1, 1),
			reference: Directory,
		})
		.unwrap();
	custody
		.insert_room_access(custody::Held {
			key: key(1, 2),
			reference: Room(8),
		})
		.unwrap();
	let mut intent = fixture();
	intent["conversations"][0]["access"] = serde_json::to_value(key::<custody::RoomAccess>(1, 2)).unwrap();
	intent["ignored"] = serde_json::json!(vec!["é".repeat(1024); 64]);
	let receipt = custody::EffectReceipt::<References> {
		introduction: Some(workspace::Introduction {
			access: key(4, 2),
			name: key(5, 3),
			callback: key(6, 4),
			opening: Text::new("opening".into()).unwrap(),
			nick: Text::new("ada".into()).unwrap(),
			registration: Text::new("00000000-0000-4000-8000-000000000001".into()).unwrap(),
		}),
		disposition: custody::Disposition::Held,
		outgoing: None,
		operation: Text::new("operation".into()).unwrap(),
		canonical_intent: Text::new("x".repeat(60000).into()).unwrap(),
		resource_generation: nz(u64::MAX),
		source: custody::Held {
			key: key(1, 1),
			reference: Source(3),
		},
		targets: List::new(vec![custody::RetainedField::RoomAccess(custody::Held {
			key: key(1, 1),
			reference: Room(7),
		})])
		.unwrap(),
		outcome: custody::Outcome::Committed {
			result: Text::new("committed".into()).unwrap(),
			retained: List::new(vec![custody::RetainedField::RoomAccess(custody::Held {
				key: key(2, 1),
				reference: Room(9),
			})])
			.unwrap(),
		},
	};
	let record = workspace::Record {
		binding: custody::ResourceBinding { resource: 41 },
		intent: workspace::Intent::decode(&intent.to_string()).unwrap(),
		fence: Default::default(),
		custody,
		outgoing: List::default(),
		bridges: Default::default(),
		continuations: Default::default(),
		effects: List::new(vec![receipt]).unwrap(),
	};
	let encoded = records::encode(&record).unwrap();
	graph(&encoded);
	assert_eq!(encoded.binding.resource, 41);
	assert!(encoded.workspace.len() > 1);
	assert!(encoded.effects[0].len() > 1);
	assert!(encoded.effects[0].iter().skip(1).all(|page| page.fields.is_empty()));
	let workspace: Vec<_> = encoded.workspace.iter().map(Vec::as_slice).collect();
	let decoded = records::decode(
		custody::ResourceBinding { resource: 41 },
		&workspace,
		encoded.custody.iter().map(restored).collect(),
		&encoded.provenance.iter().map(Vec::as_slice).collect::<Vec<_>>(),
		encoded
			.effects
			.iter()
			.map(|pages| pages.iter().map(restored).collect())
			.collect(),
	)
	.unwrap();
	assert_eq!(decoded.intent, record.intent);
	assert_eq!(decoded.custody.room_access(key(1, 2)).unwrap().reference.0, 8);
	assert!(decoded.custody.room_access(key(1, 1)).is_none());
	let effect = &decoded.effects.as_slice()[0];
	assert_eq!(effect.introduction, record.effects.as_slice()[0].introduction);
	assert_eq!(effect.source.reference.0, 3);
	let custody::RetainedField::RoomAccess(target) = &effect.targets.as_slice()[0] else {
		panic!("original target")
	};
	assert_eq!(target.reference.0, 7);
	let custody::Outcome::Committed { result, retained } = &effect.outcome else {
		panic!("committed result")
	};
	assert_eq!(result.text().as_str(), Some("committed"));
	let custody::RetainedField::RoomAccess(result) = &retained.as_slice()[0] else {
		panic!("original result")
	};
	assert_eq!(result.reference.0, 9);
	fence(decoded, &workspace);
	let mut missing = restored(&encoded.custody[0]);
	missing.fields.clear();
	assert!(matches!(
		records::decode_custody(vec![missing]),
		Err(records::Error::Fields)
	));
	let mut wrong = restored(&encoded.custody[0]);
	let custody::RetainedField::RoomAccess(field) = &mut wrong.fields[0] else {
		panic!("room is first retained role")
	};
	field.key = key(1, 3);
	assert!(matches!(
		records::decode_custody(vec![wrong]),
		Err(records::Error::Fields)
	));
	let mut reordered = workspace.clone();
	reordered.swap(0, 1);
	assert!(matches!(
		records::decode_workspace(&reordered),
		Err(records::Error::Format)
	));
	assert!(records::decode_workspace(&workspace[..workspace.len() - 1]).is_err());
	let mut unknown = encoded.workspace[0].clone();
	unknown[9] = 2;
	let mut changed = workspace.clone();
	changed[0] = &unknown;
	assert!(records::decode_workspace(&changed).is_err());
	let oversized = vec![0; records::PAGE_BYTES + 1];
	assert!(matches!(
		records::check_budget([oversized.as_slice()]),
		Err(records::Error::Capacity)
	));
	let page = vec![0; records::PAGE_BYTES];
	assert!(records::check_budget(core::iter::repeat_n(page.as_slice(), 22)).is_err());
	assert!(records::check_budget(core::iter::repeat_n(&[][..], records::MAX_PAGES + 1)).is_err());
	assert_eq!(records::SCHEMAS.len(), 4);
	assert!(records::SCHEMAS.iter().all(|schema| schema.version
		== u32::from(rooms_application::content::session::VERSION)
		&& schema.max_payload == records::PAGE_BYTES
		&& schema.max_payload + schema.max_edges * 64 < 64 * 1024));
	let mut full = custody::Custody::<References>::default();
	for i in 1..=custody::MAX_FIELDS_PER_ROLE as u64 {
		full.insert_room_access(custody::Held {
			key: key(i, 1),
			reference: Room(i),
		})
		.unwrap();
	}
	let pages = records::encode_custody(&full).unwrap();
	assert_eq!(
		pages.len(),
		custody::MAX_FIELDS_PER_ROLE.div_ceil(records::FIELDS_PER_PAGE)
	);
	let restored = records::decode_custody(pages.iter().map(restored).collect()).unwrap();
	assert_eq!(restored.room_access(key(256, 1)).unwrap().reference.0, 256);
	#[cfg(all(test, not(target_arch = "wasm32")))]
	register_family();
}

fn terminal_refusals() {
	for diagnostic in [
		"rate-limited: retry-after-ms=1000; scope=message",
		"glowcap error -2: target was not admitted",
	] {
		let receipt = custody::EffectReceipt::<References> {
			introduction: None,
			operation: Text::new("refused".into()).unwrap(),
			outgoing: None,
			disposition: custody::Disposition::Held,
			canonical_intent: Text::new("original intent".into()).unwrap(),
			resource_generation: nz(1),
			source: custody::Held {
				key: key(1, 1),
				reference: Source(7),
			},
			targets: List::default(),
			outcome: custody::Outcome::Refused {
				reason: Text::new(diagnostic.into()).unwrap(),
			},
		};
		let pages = records::encode_effect(&receipt).unwrap();
		let decoded = records::decode_effect(pages.iter().map(restored).collect()).unwrap();
		let custody::Outcome::Refused { reason } = decoded.outcome else {
			panic!("known absence must remain distinct from uncertainty")
		};
		assert_eq!(reason.text().as_str(), Some(diagnostic));
		assert_eq!(decoded.disposition, custody::Disposition::Held);
		assert_eq!(decoded.source.reference.0, 7);
	}
}

/// A receipt in the stored form 0.1.8 wrote, an `adopted` flag where
/// `disposition` is now, is a body the codec cannot parse. The session reports
/// that as saved data in another form and reads nothing from it.
fn earlier_receipt_form() {
	use serde_json::{Map, Value, json};
	let receipt = custody::EffectReceipt::<References> {
		introduction: None,
		operation: Text::new("earlier".into()).unwrap(),
		outgoing: None,
		disposition: custody::Disposition::Held,
		canonical_intent: Text::new("original intent".into()).unwrap(),
		resource_generation: nz(1),
		source: custody::Held {
			key: key(1, 1),
			reference: Source(7),
		},
		targets: List::default(),
		outcome: custody::Outcome::Unresolved,
	};
	let pages = records::encode_effect(&receipt).unwrap();
	assert_eq!(pages.len(), 1, "the fixture is one page");
	let mut page = restored(&pages[0]);
	// The page header is binary, and the body is the JSON object after it.
	let body = (0..page.payload.len())
		.find(|&at| serde_json::from_slice::<Map<String, Value>>(&page.payload[at..]).is_ok())
		.expect("a JSON body");
	let mut earlier: Map<String, Value> = serde_json::from_slice(&page.payload[body..]).unwrap();
	assert_eq!(earlier.remove("disposition"), Some(json!("held")));
	earlier.insert("adopted".into(), json!(false));
	page.payload.truncate(body);
	page.payload.extend(serde_json::to_vec(&earlier).unwrap());
	assert!(matches!(
		records::decode_effect(vec![page]),
		Err(records::Error::Json(_))
	));
}

fn graph(encoded: &records::Encoded<'_, References, i32>) {
	let input: Vec<_> = encoded
		.workspace
		.iter()
		.map(|payload| records::GraphPage {
			schema: records::WORKSPACE.id,
			version: records::WORKSPACE.version,
			payload,
			field_count: 0,
		})
		.chain(encoded.custody.iter().map(|page| records::GraphPage {
			schema: records::CUSTODY.id,
			version: records::CUSTODY.version,
			payload: &page.payload,
			field_count: page.fields.len(),
		}))
		.chain(encoded.provenance.iter().map(|payload| records::GraphPage {
			schema: records::PROVENANCE.id,
			version: records::PROVENANCE.version,
			payload,
			field_count: 0,
		}))
		.chain(encoded.effects.iter().flatten().map(|page| records::GraphPage {
			schema: records::EFFECT.id,
			version: records::EFFECT.version,
			payload: &page.payload,
			field_count: page.fields.len(),
		}))
		.collect();
	let fields: Vec<_> = encoded.custody.iter().chain(encoded.effects.iter().flatten()).collect();
	let restore = |page: usize, coordinate, index| {
		let page = page
			.checked_sub(encoded.workspace.len())
			.map(|page| {
				if page >= encoded.custody.len() {
					page - encoded.provenance.len()
				} else {
					page
				}
			})
			.and_then(|page| fields.get(page))
			.ok_or(records::Error::Fields)?;
		let field = restored(page)
			.fields
			.into_iter()
			.nth(index)
			.ok_or(records::Error::Fields)?;
		assert_eq!(field.borrowed().coordinate(), coordinate);
		Ok(field)
	};
	// A reading leaves the provenance unparsed. It answers with the rest of the
	// same record and refuses the same malformed graphs.
	let decode = |input: &[records::GraphPage<'_>]| {
		let whole = records::decode_graph(custody::ResourceBinding { resource: 41 }, input, restore);
		let reading = records::decode_reading(input, restore);
		assert_eq!(whole.is_ok(), reading.is_ok());
		let record = whole?;
		let reading = reading?;
		assert_eq!(reading.intent, record.intent);
		assert_eq!(reading.fence, record.fence);
		let held = |custody: &custody::Custody<References>| -> Vec<_> {
			custody.fields().map(|field| field.coordinate()).collect()
		};
		assert_eq!(held(&reading.custody), held(&record.custody));
		let receipts = |effects: &custody::EffectReceipts<References>| -> Vec<_> {
			effects
				.as_slice()
				.iter()
				.map(|receipt| receipt.operation.clone())
				.collect()
		};
		assert_eq!(receipts(&reading.effects), receipts(&record.effects));
		Ok::<_, records::Error>(record)
	};
	assert!(decode(&input).is_ok());
	let mut reordered = input.clone();
	reordered.swap(0, 1);
	assert!(decode(&reordered).is_err());
	assert!(decode(&input[..input.len() - 1]).is_err());
	let mut wrong_version = input.clone();
	wrong_version[1].version += 1;
	assert!(decode(&wrong_version).is_err());
	let mut missing_fields = input.clone();
	missing_fields[encoded.workspace.len()].field_count -= 1;
	assert!(decode(&missing_fields).is_err());
	let mut disguised = input.clone();
	disguised[0].field_count = 1;
	assert!(decode(&disguised).is_err());
	let mut unexpected_family = input.clone();
	unexpected_family[encoded.workspace.len()].schema = records::WORKSPACE.id;
	assert!(decode(&unexpected_family).is_err());
}

#[cfg(all(test, not(target_arch = "wasm32")))]
fn register_family() {
	use glowcap::loam::{Limits, OpenMode, Schema, Sqlite, Store};
	let path = rooms_testing::scratch::Scratch::create("records");
	let schemas: Vec<_> = records::SCHEMAS
		.iter()
		.map(|schema| Schema {
			id: schema.id,
			version: schema.version,
			max_payload: schema.max_payload,
			max_edges: schema.max_edges,
		})
		.collect();
	let mut store = Store::open(
		Sqlite {
			path: path.to_path_buf(),
			identity: [45; 16],
			mode: OpenMode::Create,
			capacity_bytes: 256 * 1024 * 1024,
		},
		&schemas,
		Limits::default(),
	)
	.unwrap();
	store.close().unwrap();
	drop(store);
}
