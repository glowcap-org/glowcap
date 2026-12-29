//! Reads of files already open pass a store that is still taking in files.
use super::*;
impl<P: Platform> ingestion::Request for Pending<P> {
	fn reads_blob(&self) -> bool {
		matches!(self.command, Command::SharedRead(..))
	}
}
pub(super) struct ReadReplies<'a, R> {
	pub(super) reads: R,
	pub(super) report: &'a mut Report,
}
impl<R: BlobAccess, P: Platform> Reads<Pending<P>> for ReadReplies<'_, R> {
	async fn answer(&mut self, pending: Pending<P>) {
		let Command::SharedRead(reader, offset, maximum, mut reply) = pending.command else {
			unreachable!("classified blob read")
		};
		let result = self
			.reads
			.read(reader.as_ref().clone(), offset, maximum)
			.await
			.and_then(|bytes| crate::archive::checked_bytes(bytes, maximum));
		resolve(&mut reply, result.map(glowcap::Argument::Bytes), self.report);
	}
}
