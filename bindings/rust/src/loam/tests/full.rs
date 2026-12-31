//! A store that adds have filled refuses the next one with its cause, reports
//! where it stands, and takes adds again once it is given room.
use super::*;

const CAPACITY: usize = 1024 * 1024;
const LARGE: Schema = Schema {
	id: 7,
	version: 1,
	max_payload: 16 * 1024,
	max_edges: 8,
};

fn a_filled_store_refuses_adds_until_it_is_resized<E: Engine>(engine: EngineFn<E>) {
	let directory = Directory::new();
	let policy = dependencies::descriptor();
	let mut store = Store::open(
		engine(&directory.0, OpenMode::Create, CAPACITY),
		&[LARGE],
		Limits::default(),
	)
	.unwrap();
	let payload = vec![7u8; LARGE.max_payload];
	let mut created = 0usize;
	let refused = loop {
		match store.create_resource(&policy, LARGE, 1, &payload, 0) {
			Ok(_) => created += 1,
			Err(refused) => break refused,
		}
		assert!(
			created * payload.len() < CAPACITY,
			"the store took more than its capacity"
		);
	};
	assert!(created != 0, "a store with room refused its first add: {refused}");
	assert_eq!(refused.code, UNCHANGED, "{refused}");
	assert!(refused.to_string().contains("StorageCapacity"), "{refused}");
	let size = store.size().unwrap().expect("an engine reports its size");
	assert!(size.used >= size.soft && size.used <= size.limit, "{size:?}");
	assert!(size.writes_refused != 0, "{size:?}");
	// The least capacity is what the store holds, so it changes nothing.
	let least = store.least_capacity().unwrap();
	assert!(least <= CAPACITY, "the store needs {least} bytes of {CAPACITY}");
	store.resize(4 * CAPACITY).unwrap();
	store
		.create_resource(&policy, LARGE, 1, &payload, 0)
		.expect("a resized store takes an add");
	store.close().unwrap();
}
#[test]
fn lmdb_filled_store_refuses_adds_until_it_is_resized() {
	a_filled_store_refuses_adds_until_it_is_resized(lmdb_engine);
}
#[test]
fn sqlite_filled_store_refuses_adds_until_it_is_resized() {
	a_filled_store_refuses_adds_until_it_is_resized(sqlite_engine);
}
#[test]
fn volatile_filled_store_refuses_adds_until_it_is_resized() {
	a_filled_store_refuses_adds_until_it_is_resized(volatile_engine);
}
