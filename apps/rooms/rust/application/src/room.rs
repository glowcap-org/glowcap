//! Rooms capability behavior shared by browser hosts and host services.
//! These are application actors above CapTP, not another transport or codec.
pub mod act;
pub mod attachment;
pub mod audience;
pub mod author;
pub mod authority;
pub mod carries;
pub mod history;
pub mod inbox;
pub mod invitation;
pub mod line;
pub mod line_ref;
pub mod links;
pub mod membership;
pub mod mentions;
pub mod message;
pub mod number;
pub mod operation;
pub mod place;
pub mod policy;
pub mod post;
pub mod profile;
pub mod queries;
pub mod receipt;
pub mod subject;
pub mod tail;
#[cfg(test)]
pub(crate) mod test_value;
pub mod threads;

/// Builds the text fields of an outgoing protocol argument list. A writer
/// whose values hold nothing but text implements this alone, and what it can
/// write is what takes no other field.
pub trait TextEncoder {
	type Value;
	fn text(&mut self, value: alloc::string::String) -> Self::Value;
}

/// Builds the data fields of an outgoing protocol argument list, the writing
/// counterpart of `ArgumentView`. The binding adapter implements this over its
/// own value type.
pub trait DataEncoder: TextEncoder {
	fn integer(&mut self, value: u64) -> Self::Value;
	fn boolean(&mut self, value: bool) -> Self::Value;
}

/// A borrowed view of an already decoded protocol argument. The binding adapter
/// implements this over its own value type. Rooms never serializes references
/// into identifiers or owns a second CapTP value representation.
pub trait ArgumentView {
	fn boolean(&self) -> Option<bool>;
	fn is_null(&self) -> bool;
	fn text(&self) -> Option<&str>;
	/// Retained document text may contain isolated UTF-16 surrogates. Adapters
	/// check this byte ceiling before copying. Wire adapters use scalar text.
	fn document(&self, maximum: usize) -> Option<crate::text::DocumentText> {
		let text = self.text()?;
		(text.len() <= maximum).then(|| text.into())
	}
	/// Only wire integers qualify. Floating-point values, including integral
	/// ones, must return None. Integers outside i128 also return None.
	fn integer(&self) -> Option<i128>;
	/// Wire floating-point numbers. Notification metadata admits
	/// safe integral numbers as well as integers. Command indices do not.
	fn float(&self) -> Option<f64>;
	/// Includes every nested occurrence (lists, sets, tagged values, and maps).
	/// The adapter retains custody and releases refused arguments after dispatch.
	fn contains_capability(&self) -> bool;
}

/// Borrowed arguments read as the arguments they borrow.
impl<A: ArgumentView> ArgumentView for &A {
	fn boolean(&self) -> Option<bool> {
		(**self).boolean()
	}
	fn is_null(&self) -> bool {
		(**self).is_null()
	}
	fn text(&self) -> Option<&str> {
		(**self).text()
	}
	fn document(&self, maximum: usize) -> Option<crate::text::DocumentText> {
		(**self).document(maximum)
	}
	fn integer(&self) -> Option<i128> {
		(**self).integer()
	}
	fn float(&self) -> Option<f64> {
		(**self).float()
	}
	fn contains_capability(&self) -> bool {
		(**self).contains_capability()
	}
}

/// Rust `String` command text is still text. Numeric-looking strings and Boolean
/// words never acquire the semantics of another wire value.
impl ArgumentView for alloc::string::String {
	fn boolean(&self) -> Option<bool> {
		None
	}
	fn is_null(&self) -> bool {
		false
	}
	fn text(&self) -> Option<&str> {
		Some(self)
	}
	fn integer(&self) -> Option<i128> {
		None
	}
	fn float(&self) -> Option<f64> {
		None
	}
	fn contains_capability(&self) -> bool {
		false
	}
}

/// Builds a consumer's owned values, the write side of `ArgumentView`: a
/// binding's arguments, a store's records, a proof's fixture. The application
/// keeps no CapTP value tree or capability representation of its own.
pub trait BuildArguments {
	type Value;
	fn text(value: &str) -> Self::Value;
	/// Text that may hold an isolated UTF-16 surrogate. A builder of UTF-8
	/// values replaces each one, and a builder whose values hold UTF-16
	/// overrides this to keep them.
	fn document(value: &crate::text::DocumentText) -> Self::Value {
		Self::text(&value.utf8_lossy())
	}
	fn integer(value: u64) -> Self::Value;
	fn boolean(value: bool) -> Self::Value;
	fn null() -> Self::Value;
	fn list(values: alloc::vec::Vec<Self::Value>) -> Self::Value;
}

/// A borrowed nested value. Returning another view must not clone a capability
/// or copy a decoded list. Only admitted application data is retained.
pub trait ListArgument: ArgumentView + Sized {
	fn list_len(&self) -> Option<usize>;
	fn at(&self, index: usize) -> Option<Self>;
}

pub mod correlation;
