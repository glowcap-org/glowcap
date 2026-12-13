//! The live objects the stand-in hosts. `hosted-<n>.json` holds the state of
//! object `n`, which each change moves through a source of its kind as a
//! session's host does, and `host`, `change`, and `withdraw` calls are logged
//! in `calls.jsonl` beside the sends, so a test reads their order. A `host`
//! call's `text` is the kind it opened and the share's detail and controls,
//! and a `change` call's `text` is the change as JSON and its `base` the
//! handle.
//!
//! The stand-in hosts nothing until a `hosting` file exists, as a session
//! that offers no live hosting refuses it, so a test about lines alone sees
//! the posts of an ordinary turn. `host-faults` and `change-faults` hold one outcome per line, and each call
//! takes the first. A failure as in `send-faults` fails the call and changes
//! nothing, `stall` never answers, `share` fails a host after the open so it
//! withdraws the object, and `ok` lets the call through. A `hold` fault waits
//! while a file with the same name plus `.hold` is present.
//!
//! An `open-under` call opens an object under a number of a hosted one. Its
//! `text` is the kind, the parent's object, and the number, and it takes its
//! outcome from `open-under-faults`. An `open` call opens one alone, with the
//! kind as its `text`, and takes its outcome from `open-faults`. A `link`
//! call names the parent's object, the number, and the target's object, and
//! takes its outcome from `link-faults`. A `share` call is logged like a `host`,
//! with `named` after a share named by a secret, and takes its outcome from
//! `share-faults`. A named share's link is the same for one secret each time.
//! A withdrawal can fail with the next outcome from `withdraw-faults`.
//!
//! The objects the bot keeps beside its turns, the operator's reference of
//! the `bot` kind and each conversation's record of the `thread` kind, take
//! each outcome from the same file with their kind and a dash before its
//! name, so an outcome planted for a turn's transcript reaches the
//! transcript.
//!
//! `control-calls` holds the calls a reader makes of a hosted object's
//! controls, one per line as `<object> <control> <verb>`, then a space and
//! the call's body when it has one. The bot is given
//! each in order, and its answer is logged as `settle` with the verb and
//! `done` or the line that refused it. A line that names no call is logged
//! as `unreadable-call`.
use super::{Base, Called, ConversationId, Files, Handle, Hosted, LineLink, Outgoing, RoomsError, RoomsErrorKind};
use super::{Live, POLL, Share, failure, rows, unreachable};
use rooms_application::{
	live::{
		Held, Source,
		hosting::{Call, CallId, ObjectId, ShareId},
	},
	word::Word,
};

/// The call a `control-calls` line names.
fn call_of(line: &str) -> Option<Called> {
	let mut parts = line.splitn(4, ' ');
	let (object, control, verb) = (parts.next()?, parts.next()?, parts.next()?);
	let body = parts.next().unwrap_or_default().as_bytes().to_vec();
	let object = ObjectId(object.parse().ok()?);
	Some(Called {
		// The stand-in is one connection that never ends.
		handle: Handle { connection: 0, object },
		call: Call {
			id: CallId(0),
			share: ShareId(0),
			object,
			control: Held(control.parse().ok()?),
			verb: Word::new(verb)?,
			body,
		},
	})
}

impl Files {
	fn hosted_file(&self, handle: Handle) -> std::path::PathBuf {
		self.directory.join(format!("hosted-{}.json", handle.object.0))
	}

	/// Write a hosted object's state whole, so a reader of its file never
	/// finds it part written.
	fn write_hosted(&self, handle: Handle, state: &impl serde::Serialize) -> Result<(), RoomsError> {
		let path = self.hosted_file(handle);
		let staged = path.with_extension("json.next");
		std::fs::write(&staged, serde_json::to_vec(state).map_err(unreachable)?)
			.and_then(|()| std::fs::rename(&staged, path))
			.map_err(unreachable)
	}

	fn log_hosting(&self, call: &str, handle: u64, text: &str) -> Result<(), RoomsError> {
		let nowhere = ConversationId::new("");
		self.log(call, &Outgoing::say(&nowhere, "", text), Base(handle))
	}

	/// The injected outcome of a hosting call, which fails or never answers.
	async fn hosting_fault(&self, file: &str) -> Result<Option<String>, RoomsError> {
		let fault = self.take(file)?;
		match fault.as_deref() {
			Some("stall") => std::future::pending().await,
			Some("hold") => {
				let held = self.directory.join(format!("{file}.hold"));
				while held.exists() {
					tokio::time::sleep(POLL).await;
				}
			}
			Some(name) => {
				if let Some(error) = failure(name) {
					return Err(error);
				}
			}
			None => {}
		}
		Ok(fault)
	}

	pub(super) async fn offer_question(&self, handle: Handle) -> Result<(), RoomsError> {
		self.log_hosting("offer-direct", handle.object.0, "")?;
		match self.hosting_fault("offer-direct-faults").await? {
			Some(_) => Ok(()),
			None => Err(RoomsError::new(
				RoomsErrorKind::Refused,
				"direct turn recovery is unavailable",
			)),
		}
	}

	/// The file a call about an object of `kind` takes its outcome from.
	fn faults(kind: &str, file: &str) -> String {
		if [
			rooms_application::agents::bot::KIND,
			rooms_application::agents::thread::KIND,
		]
		.contains(&kind)
		{
			format!("{kind}-{file}")
		} else {
			file.to_owned()
		}
	}

	/// The kind `object` was opened alone as, as the log of calls says.
	fn opened_kind(&self, object: ObjectId) -> Result<String, RoomsError> {
		let rows = rows::<serde_json::Value>(&self.directory.join("calls.jsonl"))?;
		let opened = rows.iter().find(|row| row["call"] == "open" && row["base"] == object.0);
		Ok(opened
			.and_then(|row| row["text"].as_str())
			.unwrap_or_default()
			.to_owned())
	}

	/// Refuse every object until a hosting file exists.
	fn hosting(&self) -> Result<(), RoomsError> {
		if self.directory.join("hosting").exists() {
			return Ok(());
		}
		Err(RoomsError::new(
			RoomsErrorKind::Refused,
			"the stand-in hosts nothing until a hosting file exists",
		))
	}

	pub(super) async fn host_object<K: Live>(&self, state: &K, share: &Share) -> Result<Hosted, RoomsError> {
		self.hosting()?;
		let object = self.next_object()?;
		let handle = Handle { connection: 0, object };
		let said = format!("{} detail={:?} controls={:?}", K::KIND, share.detail, share.controls);
		self.log_hosting("host", object.0, &said)?;
		let fault = self.hosting_fault("host-faults").await?;
		self.write_hosted(handle, state)?;
		if fault.as_deref() == Some("share") {
			self.withdraw_object(handle)?;
			return Err(RoomsError::new(
				RoomsErrorKind::Refused,
				"the stand-in injected a failed share",
			));
		}
		let link = LineLink::new(K::KIND, &format!("ocapn://stand-in.tcp/s/hosted-{}", object.0))
			.map_err(|invalid| RoomsError::new(RoomsErrorKind::Refused, invalid))?;
		Ok(Hosted { handle, link })
	}

	/// The id the next object opened takes: one past every object hosted
	/// or opened under another.
	fn next_object(&self) -> Result<ObjectId, RoomsError> {
		let opened = rows::<serde_json::Value>(&self.directory.join("calls.jsonl"))?
			.iter()
			.filter(|row| ["host", "open", "open-under"].iter().any(|call| row["call"] == *call))
			.count();
		Ok(ObjectId(u64::try_from(opened).map_err(unreachable)?.saturating_add(1)))
	}

	/// Open `state` alone or under a number of the object `parent`.
	pub(super) async fn open_object<K: Live>(
		&self,
		state: &K,
		under: Option<(Handle, Held)>,
	) -> Result<Handle, RoomsError> {
		match under {
			Some((parent, _)) => self.hosts(parent)?,
			None => self.hosting()?,
		}
		let object = self.next_object()?;
		let handle = Handle { connection: 0, object };
		let (call, said) = match under {
			Some((parent, number)) => (
				"open-under",
				format!("{} under={} number={}", K::KIND, parent.object.0, number.0),
			),
			None => ("open", K::KIND.to_owned()),
		};
		self.log_hosting(call, object.0, &said)?;
		self.hosting_fault(&Self::faults(K::KIND, &format!("{call}-faults")))
			.await?;
		self.write_hosted(handle, state)?;
		Ok(handle)
	}

	/// Name `target` by the number `number` of the object `parent`.
	pub(super) async fn link_object(&self, parent: Handle, number: Held, target: Handle) -> Result<(), RoomsError> {
		self.hosts(parent)?;
		self.hosts(target)?;
		let said = format!(
			"under={} number={} target={}",
			parent.object.0, number.0, target.object.0
		);
		self.log_hosting("link", parent.object.0, &said)?;
		let kind = self.opened_kind(parent.object)?;
		self.hosting_fault(&Self::faults(&kind, "link-faults")).await.map(drop)
	}

	/// Refuse an object the stand-in does not host.
	fn hosts(&self, handle: Handle) -> Result<(), RoomsError> {
		if self.hosted_file(handle).exists() {
			return Ok(());
		}
		Err(RoomsError::new(
			RoomsErrorKind::Refused,
			"the stand-in hosts no such object",
		))
	}

	pub(super) async fn share_object<K: Live>(
		&self,
		handle: Handle,
		share: &Share,
		named: Option<&super::super::ShareName>,
	) -> Result<LineLink, RoomsError> {
		let mut said = format!("{} detail={:?} controls={:?}", K::KIND, share.detail, share.controls);
		// The secret stays out of the log, as the session keeps it out of
		// the link: a named share is logged as named alone.
		if named.is_some() {
			said.push_str(" named");
		}
		self.log_hosting("share", handle.object.0, &said)?;
		self.hosting_fault(&Self::faults(K::KIND, "share-faults")).await?;
		let link = match named {
			Some(secret) => {
				use sha2::{Digest, Sha256};
				let name = rooms_application::fields::lower_hex(&Sha256::digest(secret)[..8]);
				format!("ocapn://stand-in.tcp/s/named-{name}")
			}
			None => {
				let shared = rows::<serde_json::Value>(&self.directory.join("calls.jsonl"))?
					.iter()
					.filter(|row| row["call"] == "share" && row["base"] == handle.object.0)
					.count();
				format!("ocapn://stand-in.tcp/s/hosted-{}-share-{shared}", handle.object.0)
			}
		};
		LineLink::new(K::KIND, &link).map_err(|invalid| RoomsError::new(RoomsErrorKind::Refused, invalid))
	}

	pub(super) fn withdraw_object(&self, handle: Handle) -> Result<(), RoomsError> {
		self.log_hosting("withdraw", handle.object.0, "")?;
		if let Some(error) = self.take("withdraw-faults")?.as_deref().and_then(failure) {
			return Err(error);
		}
		std::fs::remove_file(self.hosted_file(handle)).map_err(hosted_file_error)
	}

	pub(super) async fn change_object<K: Live>(&self, handle: Handle, change: &K::Change) -> Result<(), RoomsError> {
		let text = serde_json::to_string(change).map_err(unreachable)?;
		self.log_hosting("change", handle.object.0, &text)?;
		self.hosting_fault(&Self::faults(K::KIND, "change-faults")).await?;
		let path = self.hosted_file(handle);
		let held: K = serde_json::from_slice(&std::fs::read(&path).map_err(hosted_file_error)?).map_err(unreachable)?;
		let mut source = Source::new(held).map_err(|refusal| RoomsError::new(RoomsErrorKind::Refused, refusal))?;
		source
			.change(change.clone(), &mut Vec::new())
			.map_err(|refusal| RoomsError::new(RoomsErrorKind::Refused, refusal))?;
		self.write_hosted(handle, source.state())
	}

	pub(super) async fn next_call(&self) -> Called {
		loop {
			// tolerant: a file that cannot be read now is read again at the
			// next look, and its lines stay where they are.
			if let Ok(Some(line)) = self.take("control-calls") {
				match call_of(&line) {
					Some(called) => return called,
					// tolerant: the log is how a test learns its line named no
					// call, and a log that cannot be written fails its sends too.
					None => drop(self.log_hosting("unreadable-call", 0, &line)),
				}
			}
			tokio::time::sleep(POLL).await;
		}
	}

	pub(super) fn settle_call(&self, called: &Called, outcome: Result<(), &str>) -> Result<(), RoomsError> {
		let verb = called.call.verb.as_str();
		let said = match outcome {
			Ok(()) => format!("{verb} done"),
			Err(line) => format!("{verb} refused: {line}"),
		};
		self.log_hosting("settle", called.handle.object.0, &said)
	}
}

fn hosted_file_error(error: std::io::Error) -> RoomsError {
	if error.kind() == std::io::ErrorKind::NotFound {
		RoomsError::gone_live_object(error)
	} else {
		unreachable(error)
	}
}
