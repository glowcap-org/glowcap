//! Capture completion retains its writer through every storage and file wait.
use super::*;

impl<B: Backend, P: Platform> Worker<B, P> {
	/// Store a recording whose capture landed. Bytes the source could not
	/// deliver leave the line archived without them, the same line the room
	/// keeps. A line that dropped its files is stored without them. A capture
	/// cut short by an erasure or by closing is refused.
	pub(super) async fn captured(
		&mut self,
		landed: Result<(Id, Result<Vec<capture::Captured>, Error>), JoinError>,
		report: &mut Report,
	) {
		let (id, outcome) = match landed {
			Ok((id, Ok(captured))) => (id, Ok(captured)),
			Ok((id, Err(reason))) => (id, Err(Cut::Failed(reason))),
			Err(error) if error.is_cancelled() => (error.id(), Err(Cut::Cancelled)),
			Err(error) => (error.id(), Err(Cut::Failed(Error::closed(error.to_string())))),
		};
		let Some(Capturing {
			erased,
			record,
			nick,
			writer,
			files,
			answer,
			_custody,
			..
		}) = self.capturing.remove(&id)
		else {
			unreachable!("every capture task parks its recording");
		};
		let outcome = if erased {
			Err(Cut::Cancelled)
		} else if files == FileRecording::NoFiles {
			Ok(Vec::new())
		} else {
			outcome
		};
		let result = match outcome {
			Ok(captured) => self.store(&writer, record, &nick, captured, files, report).await,
			Err(Cut::Failed(reason)) => {
				let files = FileRecording::MetadataOnly(MetadataReason::SourceFailed(reason.to_string()));
				self.store(&writer, record, &nick, Vec::new(), files, report).await
			}
			Err(Cut::Cancelled) => Err(Error::closed(
				"the archive let this line go before its file bytes arrived",
			)),
		};
		recorded(answer, result, report);
	}
	pub(super) async fn local_ready(&mut self) -> Result<(), Error> {
		if let Some(source) = &self.erase_source_required {
			self.backend.clear_source(source).await?;
			self.standings.clear_source(source);
			self.erase_source_required = None;
		}
		Ok(())
	}
	/// Write one recording and its standing to its destination.
	pub(super) async fn store(
		&mut self,
		writer: &Writer<P>,
		record: Record,
		nick: &str,
		captured: Vec<capture::Captured>,
		files: FileRecording,
		report: &mut Report,
	) -> Result<Recorded, Error> {
		let standing = match writer {
			Writer::Device => {
				self.local_ready().await?;
				self.standings.prepare(&record, nick)
			}
			Writer::Held(_) => rooms_application::archive::recording::Standings::default().prepare(&record, nick),
		}
		.map_err(Error::invalid_by)?;
		let revision = self.put(writer, record, captured, report).await?;
		let standing = match standing {
			None => Ok(None),
			Some(standing) => match self.put(writer, standing.clone(), Vec::new(), report).await {
				Err(error) => Err(error),
				Ok(revision) => match writer {
					Writer::Device => self.standings.remember(standing).map_err(Error::invalid_by),
					Writer::Held(_) => Ok(()),
				}
				.map(|()| Some(revision)),
			},
		};
		Ok(Recorded {
			revision,
			standing,
			files,
		})
	}
	async fn put(
		&mut self,
		writer: &Writer<P>,
		record: Record,
		files: Vec<capture::Captured>,
		report: &mut Report,
	) -> Result<u64, Error> {
		let mut reads = ReadReplies {
			reads: self.backend.blob_access(),
			report,
		};
		let revision = match writer {
			Writer::Held(archive) if files.is_empty() => archive.put(&record).await.map_err(Error::peer)?,
			Writer::Held(archive) => {
				let files = files.into_iter().map(capture::Captured::into_source).collect();
				self.requests
					.during(archive.put_sources(&self.sources, &record, files), &mut reads)
					.await
					.map_err(Error::peer)?
			}
			Writer::Device if files.is_empty() => self.backend.put(record).await?,
			Writer::Device => {
				self.requests
					.during(self.backend.put_files(record, &files), &mut reads)
					.await?
			}
		};
		rooms_application::fields::SafeInteger::<true>::new(revision)
			.map(|n| n.get())
			.ok_or_else(|| Error::storage_message("archive backend returned an invalid revision"))
	}
}
