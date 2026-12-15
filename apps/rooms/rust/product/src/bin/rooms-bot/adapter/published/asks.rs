//! The adapter's requests that wait for the client, by the key the agent
//! answers each under. At most [`MAX_ASKS`] wait, and a request that reuses
//! the id of one that waits is refused.
use super::super::plug::{Event, MAX_ASKS, Out};
use crate::bot::harness::acp::rpc;
use serde_json::Value;
use std::collections::BTreeMap;

#[derive(Default)]
pub(super) struct Asks(BTreeMap<String, Asked>);

/// A request of the adapter's that waits for the client.
struct Asked {
	id: Value,
	method: String,
}

impl Asks {
	/// The adapter asks the client something, as `params`.
	pub(super) fn asked(&mut self, id: Value, method: String, params: Value) -> Out {
		let key = id.to_string();
		if self.0.contains_key(&key) {
			let detail = "the adapter reused the id of a request that waits";
			return Out::lines([rpc::error(&id, rpc::INVALID_REQUEST, detail)]);
		}
		if self.0.len() >= MAX_ASKS {
			let detail = "too many of the adapter's requests wait for the client";
			return Out::lines([rpc::error(&id, rpc::INTERNAL_ERROR, detail)]);
		}
		self.0.insert(
			key.clone(),
			Asked {
				id,
				method: method.clone(),
			},
		);
		Out::events([Event::Ask {
			key,
			method: method.into(),
			params,
		}])
	}

	/// The adapter withdrew its request `requestId` with `$/cancel_request`.
	/// It still hears the answer to a cancelled request, and the client stops
	/// waiting on the question. A request that does not wait changes nothing.
	pub(super) fn withdrawn(&mut self, params: &Value) -> Out {
		let Some(key) = params.get("requestId").map(Value::to_string) else {
			return Out::default();
		};
		let Some(Asked { id, method }) = self.0.remove(&key) else {
			return Out::default();
		};
		Out {
			events: vec![Event::Withdrawn(key)],
			lines: vec![rpc::cancelled(&id, &method, "the agent withdrew the request")],
		}
	}

	/// The client answered the request of `key` with `result`, or withdrew
	/// it when there is none.
	pub(super) fn answer(&mut self, key: &str, result: Option<&Value>) -> Out {
		let Some(Asked { id, method }) = self.0.remove(key) else {
			return Out::default();
		};
		Out::lines([match result {
			Some(result) => rpc::result(&id, result.clone()),
			None => rpc::cancelled(&id, &method, "the client withdrew the request"),
		}])
	}
}
