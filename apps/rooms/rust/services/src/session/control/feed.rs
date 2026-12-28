//! The local journal records presentation only. A row names its live event
//! by token, and the session's activity holds that event for as long as the
//! token answers.
use super::{failure::Failure, worker};
use crate::session::{Event, Local};
use serde_json::json;
use std::cell::{Cell, RefCell};
pub(super) type Application = Local;
pub(super) struct Feed {
	pub app: Application,
	pub inbox: worker::Worker,
	pub invitations: super::invitations::Invitations,
	pub failure: RefCell<Option<Failure>>,
	pub cursor: Cell<u64>,
}
impl Feed {
	pub fn new(app: Application, inbox: worker::Worker, invitations: super::invitations::Invitations) -> Self {
		Self {
			app,
			inbox,
			invitations,
			failure: RefCell::new(None),
			cursor: Cell::new(0),
		}
	}
	pub async fn receive(&self, token: u64, event: Event) -> Result<(), Failure> {
		let files = event
			.files
			.iter()
			.map(|file| {
				json!({"name":file.description.name(),
			"mime":file.description.mime(),"size":file.description.size()})
			})
			.collect::<Vec<_>>();
		let mut data: serde_json::Value = serde_json::from_str(&event.data)?;
		data["notice"]["history"] = event
			.history()
			.map_or(serde_json::Value::Null, rooms_application::archive::history_data);
		let token = self.app.activity.token(token).map_err(Failure::uncertain)?;
		self.inbox
			.event(json!({"event":data,"live":token,"files":files,
			"incoming":event.incoming.as_ref().map(|incoming|incoming.role())}))
			.await
			.map(|_| ())
	}
	pub async fn ack(&self, ids: Vec<u64>) -> Result<serde_json::Value, Failure> {
		self.inbox.ack(ids).await
	}
}
