//! Read provider write receipts independently of transcript publication.
use crate::bot::harness::acp::answer_delivery;
use std::{
	collections::{BTreeMap, VecDeque, btree_map::Entry},
	sync::{Arc, Mutex, PoisonError},
};
use tokio::{
	io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, BufReader},
	sync::oneshot,
	time::Instant,
};

/// The publisher's answer reservations bound the pending entries. A closed
/// lane refuses further registrations and settles every remaining waiter.
#[derive(Clone)]
pub(super) struct Receipts(Arc<Mutex<Option<Pending>>>);
type Pending = BTreeMap<u64, (Instant, oneshot::Sender<bool>)>;

impl Receipts {
	pub(super) fn new() -> Self {
		Self(Arc::new(Mutex::new(Some(Pending::new()))))
	}

	pub(super) fn wait(&self, id: u64, deadline: Instant) -> Option<oneshot::Receiver<bool>> {
		let mut entries = self.0.lock().unwrap_or_else(PoisonError::into_inner);
		let entries = entries.as_mut()?;
		entries.retain(|_, (_, sender)| !sender.is_closed());
		let Entry::Vacant(entry) = entries.entry(id) else {
			return None;
		};
		let (sent, reported) = oneshot::channel();
		entry.insert((deadline, sent));
		Some(reported)
	}

	pub(super) fn written(&self, id: u64, written: bool) {
		let entry = self
			.0
			.lock()
			.unwrap_or_else(PoisonError::into_inner)
			.as_mut()
			.and_then(|entries| entries.remove(&id));
		if let Some((deadline, sender)) = entry
			&& Instant::now() < deadline
		{
			let _ = sender.send(written);
		}
	}

	fn close(&self) {
		let entries = self.0.lock().unwrap_or_else(PoisonError::into_inner).take();
		drop(entries);
	}
}

pub(super) async fn read_tail(stderr: impl AsyncRead + Unpin, receipts: Option<&Receipts>, limit: usize) -> String {
	let mut stderr = BufReader::with_capacity(limit, stderr);
	let mut chunk = Vec::with_capacity(limit);
	let mut kept = VecDeque::with_capacity(limit);
	let mut starts_line = true;
	// tolerant: a diagnostic read error leaves the tail read so far available.
	while let Ok(count) = (&mut stderr).take(limit as u64).read_until(b'\n', &mut chunk).await {
		if count == 0 {
			break;
		}
		let at_start = starts_line;
		starts_line = chunk.last() == Some(&b'\n');
		let mut diagnostic = chunk.as_slice();
		if let Some(receipts) = receipts.filter(|_| at_start) {
			if let Some((id, written)) = answer_delivery::read(&chunk) {
				receipts.written(id, written);
				chunk.clear();
				continue;
			}
			if chunk.starts_with(&[answer_delivery::START; 2]) {
				diagnostic = &chunk[1..];
			}
		}
		let trim = (kept.len() + diagnostic.len()).saturating_sub(limit);
		kept.drain(..trim);
		kept.extend(diagnostic);
		chunk.clear();
	}
	if let Some(receipts) = receipts {
		receipts.close();
	}
	String::from_utf8_lossy(kept.make_contiguous()).into_owned()
}
