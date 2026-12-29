//! Exclusive document effects and custody across cancelled observations.
use rooms_application::documents::WriteFailure;
use std::future::Future;
#[cfg(test)]
pub(crate) mod volatile;

#[derive(Debug)]
#[must_use = "a retired operation's result must be observed"]
pub enum Completion<E> {
	Read(Result<Option<Vec<u8>>, E>),
	Write(Result<(), WriteFailure<E>>),
}

/// One exclusive credential document. Read bounds apply before allocation.
/// Replacement validates its encoding and byte ceiling before admission.
/// Dropping an observer must retain admitted work and its storage lease until
/// finish_pending observes the actual outcome. Read and replace refuse while an
/// earlier observation remains pending. Implementations need not suspend.
pub trait Document {
	type Error: std::error::Error + 'static;
	fn has_pending(&self) -> bool;
	fn read(&mut self) -> impl Future<Output = Result<Option<Vec<u8>>, Self::Error>>;
	fn replace(&mut self, bytes: Vec<u8>) -> impl Future<Output = Result<(), WriteFailure<Self::Error>>>;
	fn finish_pending(&mut self) -> impl Future<Output = Option<Completion<Self::Error>>>;
}
