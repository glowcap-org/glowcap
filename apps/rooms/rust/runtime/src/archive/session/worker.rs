use super::*;
use crate::archive::{
	BlobAccess,
	ingestion::{self, Queue, Reads},
};
use glowcap::Argument;
use rooms_application::archive::index::Page;
use std::collections::HashMap;
use tokio::task::{Id, JoinError, JoinSet};
mod reads;
mod recording;
use reads::ReadReplies;
mod shared_blobs;
mod writer;
use writer::Writer;
/// A recording whose file bytes are still arriving from their source. The
/// worker keeps answering everything else meanwhile and stores the record
/// when the last byte lands, so one slow or vanished source never holds
/// history reads behind it.
struct Capturing<P: Platform> {
	abort: tokio::task::AbortHandle,
	erased: bool,
	/// The line as it last changed. This is the one stored.
	record: Record,
	nick: String,
	writer: Writer<P>,
	files: FileRecording,
	answer: Answer<Recorded>,
	/// Admission charged until the record is stored or refused.
	_custody: Custody,
}
pub struct Worker<B, P: Platform> {
	state: Rc<State<P>>,
	runtime: Rc<Runtime>,
	requests: Queue<Pending<P>>,
	finished: watch::Sender<Option<Report>>,
	backend: B,
	sources: rooms_glowcap::client::sources::Sources<P>,
	erase_source_required: Option<DocumentText>,
	standings: rooms_application::archive::recording::Standings,
	captures: JoinSet<Result<Vec<capture::Captured>, Error>>,
	capturing: HashMap<Id, Capturing<P>>,
}
impl<B: Backend, P: Platform> Worker<B, P> {
	pub(super) fn new(
		runtime: Rc<Runtime>,
		backend: B,
		state: Rc<State<P>>,
		requests: mpsc::Receiver<Pending<P>>,
		finished: watch::Sender<Option<Report>>,
	) -> Self {
		Self {
			requests: Queue::new(requests),
			finished,
			backend,
			sources: rooms_glowcap::client::sources::Sources::new(state.platform.clone()),
			state,
			runtime,
			erase_source_required: None,
			standings: Default::default(),
			captures: JoinSet::new(),
			capturing: HashMap::new(),
		}
	}
	/// A line can change while its files are still arriving. Each recording in
	/// flight stores the change, so bytes that land late never bring back text
	/// its author replaced or withdrew. Files the change dropped are not waited
	/// for. Answers the change with the files it keeps, so it still lists them
	/// if their bytes never land.
	fn supersede(&mut self, mut changed: Record) -> Record {
		for capture in self.capturing.values_mut() {
			if capture.record.coordinates() != changed.coordinates() {
				continue;
			}
			changed = changed.prepare_put(Some(&capture.record));
			if !changed.keeps_files_of(&capture.record) {
				capture.files = FileRecording::NoFiles;
				capture.abort.abort();
			}
			capture.record = changed.clone();
		}
		changed
	}
	pub async fn run(mut self) -> Report {
		let mut stop = self.state.stop.subscribe();
		let mut report = Report::default();
		loop {
			if *stop.borrow() {
				self.requests.close();
			}
			let pending = tokio::select! {
				pending = self.requests.next() => pending,
				Some(landed) = self.captures.join_next_with_id(), if !self.captures.is_empty() => {
					self.captured(landed, &mut report).await;
					continue;
				}
				_ = stop.changed(), if !self.requests.is_closed() => continue,
			};
			let Some(Pending { command, _permit }) = pending else {
				break;
			};
			match command {
				Command::SharedReader(mut request) => {
					let result = self.shared_reader(&request).await.map(Argument::Reference);
					resolve(&mut request.reply, result, &mut report);
				}
				Command::SharedRead(reader, offset, maximum, mut reply) => {
					let result = self.shared_read(&reader, offset, maximum).await.map(Argument::Bytes);
					resolve(&mut reply, result, &mut report);
				}
				Command::SharedPage(filter, after, limit, mut reply) => {
					let result = self.shared_page(&filter, after, limit).await.and_then(|page| {
						rooms_glowcap::archive::page_row(&page, &filter, after, limit).map_err(Error::invalid_by)
					});
					let delivered = match result {
						Ok(page) => {
							report.completed += 1;
							reply.fulfill(&page)
						}
						Err(error) => {
							report.refused += 1;
							reply.break_with(&error.into_refusal())
						}
					};
					if delivered.is_err() {
						report.lost_replies += 1;
					}
				}
				Command::ClearSource(source, answer) => {
					let result = async {
						self.local_ready().await?;
						for capture in self
							.capturing
							.values_mut()
							.filter(|capture| capture.record.coordinates().source == source)
						{
							capture.erased = true;
							capture.abort.abort();
						}
						self.erase_source_required = Some(source);
						self.local_ready().await
					}
					.await;
					complete(answer, result, &mut report);
				}
				Command::Record(destination, record, nick, capture, files, answer) => {
					let record = self.supersede(record);
					match capture {
						None => {
							let result = match self.writer(destination).await {
								Ok(writer) => self.store(&writer, record, &nick, Vec::new(), files, &mut report).await,
								Err(error) => Err(error),
							};
							recorded(answer, result, &mut report);
						}
						Some(capture) => match self.writer(destination).await {
							Ok(writer) => {
								let abort = self.captures.spawn_local(capture.finish());
								let id = abort.id();
								self.capturing.insert(
									id,
									Capturing {
										abort,
										erased: false,
										record,
										nick,
										writer,
										files,
										answer,
										_custody: _permit,
									},
								);
							}
							Err(error) => {
								capture.discard().await;
								complete(answer, Err(error), &mut report);
							}
						},
					}
				}
			}
		}
		// Closing does not wait on sources that may never answer; a line still
		// capturing is refused, and its owner hears that rather than nothing.
		self.captures.abort_all();
		while let Some(landed) = self.captures.join_next_with_id().await {
			self.captured(landed, &mut report).await;
		}
		self.finished.send_replace(Some(report.clone()));
		report
	}

	async fn shared_page(&mut self, filter: &Filter, after: u64, limit: usize) -> Result<Page, Error> {
		self.local_ready().await?;
		let page = self.backend.read(filter, after, limit).await?;
		// A page that does not fit the read it answers is the archive's failure.
		page.validate(filter, after, limit)
			.map_err(|error| Error::storage_message(error.to_string()))?;
		Ok(page)
	}
}
fn complete<T>(answer: Answer<T>, result: Result<T, Error>, report: &mut Report) {
	if result.is_ok() {
		report.completed += 1;
	} else {
		report.refused += 1;
	}
	if answer.send(result).is_err() {
		report.lost_replies += 1;
	}
}
fn resolve(reply: &mut glowcap::Resolver, result: Result<glowcap::Argument, Error>, report: &mut Report) {
	let delivered = match result {
		Ok(value) => match reply.fulfill_value(&value) {
			Ok(()) => {
				report.completed += 1;
				Ok(())
			}
			Err(error) => {
				report.refused += 1;
				reply.break_with(&error.to_string())
			}
		},
		Err(error) => {
			report.refused += 1;
			reply.break_with(&error.into_refusal())
		}
	};
	if delivered.is_err() {
		report.lost_replies += 1;
	}
}
/// `complete` for a recording, counting what it could not fully keep.
fn recorded(answer: Answer<Recorded>, result: Result<Recorded, Error>, report: &mut Report) {
	if let Ok(receipt) = &result {
		if receipt.standing.is_err() {
			report.partial_recordings += 1;
		}
		if matches!(receipt.files, FileRecording::MetadataOnly(_)) {
			report.metadata_only_recordings += 1;
		}
	}
	complete(answer, result, report);
}
/// How a capture landed without its bytes: cut off by this worker, or failed
/// by its source.
enum Cut {
	Cancelled,
	Failed(Error),
}

impl<B, P: Platform> Drop for Worker<B, P> {
	fn drop(&mut self) {
		self.state.stop.send_replace(true);
	}
}
