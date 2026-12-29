use rooms_application::documents::{DocumentError, MAX_BRIDGE_SECRETS_BYTES, bridge_secrets};

pub fn run() {
	let fixture: serde_json::Value = serde_json::from_str(include_str!("../fixtures/session-documents.json")).unwrap();
	assert_eq!(
		fixture["ceilings"]["bridge-secrets"].as_u64().unwrap(),
		MAX_BRIDGE_SECRETS_BYTES as u64
	);
	for row in fixture["decoded"].as_array().unwrap() {
		let input: Vec<u8> = row["input"]
			.as_array()
			.unwrap()
			.iter()
			.map(|b| b.as_u64().unwrap() as u8)
			.collect();
		assert_eq!(bridge_secrets(&input).ok(), row["text"].as_str());
	}
	assert_eq!(
		bridge_secrets(&vec![b'x'; MAX_BRIDGE_SECRETS_BYTES + 1]),
		Err(DocumentError::TooLarge)
	);
}
