//! Host-scoped capability identities and Passable value projection.

use std::cell::Cell;
use std::rc::Rc;

#[cfg(feature = "async")]
use crate::{Error, Result, sys};

/// Reserve a complete C descriptor array before lending pointers to it.
/// A local allocation failure has no C diagnostic to read.
#[cfg(feature = "async")]
#[inline]
pub(crate) fn descriptor_buffer<T>(len: usize) -> Result<Vec<T>> {
	let mut buffer = Vec::new();
	buffer
		.try_reserve_exact(len)
		.map_err(|_| Error::with_transport_detail(sys::ERR_INTERNAL, None))?;
	Ok(buffer)
}

/// An opaque capability identity in one Host. It is never a wire position and
/// its shape does not reveal whether the target is local, remote, or routed
/// through a handoff. `PartialEq` and `Hash` read that immutable identity only.
/// Occurrence-local release state does not change Target equality. The raw id
/// and C layout stay private to the binding.
#[derive(Debug, Clone)]
pub struct Ref(Rc<Occurrence>);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ReleaseState {
	#[cfg(feature = "async")]
	Live,
	#[cfg(feature = "loam")]
	Borrowed,
	Spent,
}

/// Clones share one release right. Independent projections of the same id
/// have distinct occurrences, even when their public identities compare equal.
#[derive(Debug)]
struct Occurrence {
	id: u64,
	state: Cell<ReleaseState>,
	#[cfg(feature = "async")]
	owner: std::cell::OnceCell<std::rc::Weak<crate::host::HostShared>>,
}

#[cfg(feature = "async")]
impl Drop for Occurrence {
	fn drop(&mut self) {
		if self.state.get() == ReleaseState::Live
			&& let Some(host) = self.owner.get().and_then(std::rc::Weak::upgrade)
			&& !host.raw().is_null()
		{
			// Drop can run inside a behavior. Only the Host drain calls C.
			host.gc_pending.borrow_mut().push_back(self.id);
			host.kick_committed();
		}
	}
}

impl PartialEq for Ref {
	fn eq(&self, other: &Self) -> bool {
		self.0.id == other.0.id
	}
}

impl Eq for Ref {}

impl std::hash::Hash for Ref {
	fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
		self.0.id.hash(state);
	}
}

impl Ref {
	pub fn released(&self) -> bool {
		self.0.state.get() == ReleaseState::Spent
	}

	#[cfg(feature = "async")]
	pub(crate) fn restore_refused_release(&self) {
		self.0.state.set(ReleaseState::Live);
	}

	#[cfg(feature = "async")]
	pub(crate) fn id(&self) -> u64 {
		self.0.id
	}
}

#[cfg(feature = "async")]
impl Ref {
	pub(crate) fn is_tracked(&self) -> bool {
		self.0.owner.get().is_some()
	}

	pub(crate) fn track(&self, host: &Rc<crate::host::HostShared>) {
		self.0.owner.get_or_init(|| Rc::downgrade(host));
	}

	pub(crate) fn bare_id(id: u64) -> Self {
		Self::new(id, ReleaseState::Live)
	}

	fn new(id: u64, state: ReleaseState) -> Self {
		Self(Rc::new(Occurrence {
			id,
			state: Cell::new(state),
			owner: std::cell::OnceCell::new(),
		}))
	}

	pub(crate) fn owned(host: &Rc<crate::host::HostShared>, id: u64) -> Self {
		let reference = Self::bare_id(id);
		reference.track(host);
		reference
	}

	/// Own this capability independently on the given Host. The returned
	/// occurrence survives releasing this one, and its final drop releases
	/// its retain. Ordinary clones still share one occurrence.
	/// Each occurrence allocates once for its identity and release state.
	///
	/// Foreign, released and closed-Host references are refused before the
	/// retain is acquired. This neither calls the target nor certifies it.
	pub fn retain_for(&self, host: &crate::Host) -> Result<Ref> {
		let shared = host.shared();
		shared.guard_handle()?;
		let raw = self.to_sys()?;
		let mut retained = sys::GlowcapReference { id: 0 };
		// SAFETY: shared keeps the checked Host handle live. raw is a live
		// occurrence and the callee validates its ownership before retaining.
		// retained is a writable local out-parameter, read only on success.
		crate::host::check_host(unsafe { sys::host::glowcap_host_ref_retain(shared.raw(), &raw, &mut retained) })?;
		Ok(Ref::owned(&shared, retained.id))
	}

	pub(crate) fn to_sys(&self) -> Result<sys::GlowcapReference> {
		Ok(sys::GlowcapReference { id: self.live_id()? })
	}

	pub(crate) fn live_id(&self) -> Result<u64> {
		if self.released() {
			return Err(Error::with_detail(
				sys::ERR_INVALID_ARGUMENT,
				"this capability was released and is no longer usable".to_string(),
			));
		}
		Ok(self.id())
	}

	#[cfg(feature = "loam")]
	pub(crate) fn borrowed(r: &sys::GlowcapReference) -> Ref {
		Self::new(r.id, ReleaseState::Borrowed)
	}

	pub(crate) fn begin_release(&self) -> Result<sys::GlowcapReference> {
		#[cfg(feature = "loam")]
		if self.0.state.get() == ReleaseState::Borrowed {
			return Err(Error::with_detail(
				sys::ERR_INVALID_ARGUMENT,
				"the Loam call owns this reference".into(),
			));
		}
		let raw = self.to_sys()?;
		self.0.state.set(ReleaseState::Spent);
		Ok(raw)
	}
}

/// A passable argument value.
#[derive(Debug, Clone, PartialEq)]
pub enum Argument {
	Integer(i64),
	Float(f64),
	Boolean(bool),
	Bytes(Vec<u8>),
	String(String),
	Symbol(String),
	/// A fulfilled OCapN Error value. This is data, not a Rust `Err`. A broken
	/// remote reply is reported separately by the promise/session API.
	Error(String),
	Void,
	Reference(Ref),
	List(Vec<Argument>),
	Set(Vec<Argument>),
	Tagged {
		tag: String,
		value: Vec<Argument>,
	},
	Keyword(String),
	/// An arbitrary-precision OCapN Integer outside `i64` (ADR-0005): the sign
	/// plus the canonical decimal magnitude (ASCII digits, no leading zero).
	/// Parse `digits` into your own bignum type. glowcap transports and
	/// compares the value, it does not compute with it.
	BigInteger {
		negative: bool,
		digits: String,
	},
	/// A list of `i64` integers sent as one run (ADR-0064). It is the same OCapN value as a `List` of `Integer`s and
	/// encodes to the same bytes, but the library reads the words where they lie. A list of integers from a peer
	/// arrives as `List`.
	Integers(Vec<i64>),
	/// An OCapN Struct: unordered, uniquely named String fields. The vector
	/// preserves received order for inspection. OCapN equality ignores it.
	Struct(Vec<(String, Argument)>),
	/// A [`RemotePromise`](crate::RemotePromise) this Host returned, passed to
	/// a Session or Host send in any state (ADR-0068): build it with
	/// `Argument::from(&promise)`. The Host carries it as a capability for its
	/// answer, and it never arrives.
	#[cfg(feature = "async")]
	Promise(crate::PromiseArgument),
}

impl Argument {
	/// The integer, if this is an [`Argument::Integer`] (an `i64`-range value.
	/// A larger OCapN integer arrives as [`Argument::BigInteger`]).
	pub fn as_i64(&self) -> Option<i64> {
		match self {
			Argument::Integer(v) => Some(*v),
			_ => None,
		}
	}

	/// The float, if this is an [`Argument::Float`].
	pub fn as_f64(&self) -> Option<f64> {
		match self {
			Argument::Float(v) => Some(*v),
			_ => None,
		}
	}

	/// The boolean, if this is an [`Argument::Boolean`].
	pub fn as_bool(&self) -> Option<bool> {
		match self {
			Argument::Boolean(v) => Some(*v),
			_ => None,
		}
	}

	/// The text, if this is an [`Argument::String`].
	pub fn as_str(&self) -> Option<&str> {
		match self {
			Argument::String(s) => Some(s),
			_ => None,
		}
	}

	/// The bytes, if this is an [`Argument::Bytes`].
	pub fn as_bytes(&self) -> Option<&[u8]> {
		match self {
			Argument::Bytes(b) => Some(b),
			_ => None,
		}
	}

	/// The element list, if this is an [`Argument::List`].
	pub fn as_list(&self) -> Option<&[Argument]> {
		match self {
			Argument::List(items) => Some(items),
			_ => None,
		}
	}

	/// Whether this is [`Argument::Void`] (the OCapN void / "no value").
	pub fn is_void(&self) -> bool {
		matches!(self, Argument::Void)
	}
}

// Plain-value conversions so an argument list reads as plain Rust values:
// `&[42.into(), "hi".into(), (&cap).into()]`. Integers and floats each take a
// single concrete impl (`i64`, `f64`) so a bare literal still infers, `5.into()`
// is unambiguous. `Ref` already converts in `session.rs`.
impl From<i64> for Argument {
	fn from(v: i64) -> Argument {
		Argument::Integer(v)
	}
}

impl From<f64> for Argument {
	fn from(v: f64) -> Argument {
		Argument::Float(v)
	}
}

impl From<bool> for Argument {
	fn from(v: bool) -> Argument {
		Argument::Boolean(v)
	}
}

impl From<&str> for Argument {
	fn from(v: &str) -> Argument {
		Argument::String(v.to_string())
	}
}

impl From<String> for Argument {
	fn from(v: String) -> Argument {
		Argument::String(v)
	}
}

impl From<Vec<u8>> for Argument {
	fn from(v: Vec<u8>) -> Argument {
		Argument::Bytes(v)
	}
}

impl From<&[u8]> for Argument {
	fn from(v: &[u8]) -> Argument {
		Argument::Bytes(v.to_vec())
	}
}

impl From<()> for Argument {
	fn from(_: ()) -> Argument {
		Argument::Void
	}
}

impl From<Ref> for Argument {
	fn from(r: Ref) -> Argument {
		Argument::Reference(r)
	}
}

impl From<Vec<Argument>> for Argument {
	fn from(items: Vec<Argument>) -> Argument {
		Argument::List(items)
	}
}

/// Who owns each reference in a projected tree. A vow can acquire an
/// automatic owner later, while a Loam call never transfers its retain.
#[cfg(feature = "async")]
#[derive(Clone, Copy)]
pub(crate) enum Projection<'a> {
	Manual,
	Owned(&'a Rc<crate::host::HostShared>),
	#[cfg(feature = "loam")]
	Borrowed,
}

/// Project a received C argument tree into owned Rust values.
///
/// # Safety
/// `c` must point to a valid `GlowcapArgument` whose borrowed views are live
/// for the duration of the call.
#[cfg(feature = "async")]
pub(crate) unsafe fn arg_from_sys(c: &sys::GlowcapArgument) -> Result<Argument> {
	// SAFETY: the caller supplies the live views required by the decoder.
	unsafe { decode_argument(c, Projection::Manual) }
}

/// Copy a tree and apply the caller's ownership policy at each reference.
///
/// # Safety
/// All nested C views must remain valid for the copy. Each owned reference
/// must transfer a distinct retain on the supplied Host.
#[cfg(feature = "async")]
pub(crate) unsafe fn decode_argument(c: &sys::GlowcapArgument, projection: Projection<'_>) -> Result<Argument> {
	// SAFETY: every arm reads the view the caller's contract above declares
	// live, so one block covers the whole projection rather than repeating that
	// one sentence at a dozen leaves.
	Ok(unsafe {
		match c.kind {
			sys::ARG_INTEGER => Argument::Integer(c.integer),
			sys::ARG_FLOAT64 => Argument::Float(c.float64),
			sys::ARG_BOOLEAN => Argument::Boolean(c.boolean != 0),
			sys::ARG_BYTES => Argument::Bytes(bytes_from_sys(c)),
			sys::ARG_STRING => Argument::String(text_from_sys(c)),
			sys::ARG_SYMBOL => Argument::Symbol(text_from_sys(c)),
			sys::ARG_ERROR => Argument::Error(text_from_sys(c)),
			sys::ARG_REFERENCE => Argument::Reference(match projection {
				Projection::Manual => Ref::bare_id(c.reference.id),
				Projection::Owned(host) => Ref::owned(host, c.reference.id),
				#[cfg(feature = "loam")]
				Projection::Borrowed => Ref::borrowed(&c.reference),
			}),
			sys::ARG_LIST => Argument::List(decode_arguments(c.items, c.items_len, projection)?),
			sys::ARG_SET => Argument::Set(decode_arguments(c.items, c.items_len, projection)?),
			sys::ARG_TAGGED => Argument::Tagged {
				tag: text_from_sys(c),
				value: decode_arguments(c.items, c.items_len, projection)?,
			},
			sys::ARG_KEYWORD => Argument::Keyword(text_from_sys(c)),
			sys::ARG_VOID => Argument::Void,
			sys::ARG_BIG_INTEGER => Argument::BigInteger {
				negative: c.boolean != 0,
				digits: text_from_sys(c),
			},
			sys::ARG_INTEGERS => Argument::Integers(integers_from_sys(c)?),
			sys::ARG_STRUCT => Argument::Struct(struct_from_sys(c.items, c.items_len, projection)?),
			other => {
				return Err(Error::with_detail(
					sys::ERR_INTERNAL,
					format!("glowcap ABI returned unknown argument kind {other}"),
				));
			}
		}
	})
}

/// Copy an Integers run out of the C view. A null pointer reads as empty.
///
/// # Safety
/// `c.bytes` must be valid for `c.bytes_len` bytes when non-null.
#[cfg(feature = "async")]
unsafe fn integers_from_sys(c: &sys::GlowcapArgument) -> Result<Vec<i64>> {
	if c.bytes.is_null() && c.bytes_len == 0 {
		return Ok(Vec::new());
	}
	if c.bytes.is_null() || !c.bytes.cast::<i64>().is_aligned() || !c.bytes_len.is_multiple_of(8) {
		return Err(Error::with_detail(
			sys::ERR_INTERNAL,
			"glowcap ABI returned a malformed Integers run".into(),
		));
	}
	// SAFETY: the pointer is non-null and 8-aligned, and the caller declares `bytes_len` readable bytes there.
	Ok(unsafe { core::slice::from_raw_parts(c.bytes.cast::<i64>(), c.bytes_len / 8) }.to_vec())
}

#[cfg(feature = "async")]
unsafe fn struct_from_sys(
	ptr: *const sys::GlowcapArgument,
	len: usize,
	projection: Projection<'_>,
) -> Result<Vec<(String, Argument)>> {
	if !len.is_multiple_of(2) {
		return Err(Error::with_detail(
			sys::ERR_INTERNAL,
			"glowcap ABI returned an odd Struct item count".into(),
		));
	}
	if ptr.is_null() {
		return Ok(Vec::new());
	}
	let mut entries = Vec::with_capacity(len / 2);
	for i in (0..len).step_by(2) {
		// SAFETY: the caller declares `len` valid entries at `ptr`, and the
		// odd-count and null refusals above have already run, so both indices
		// are in range.
		let key = unsafe { &*ptr.add(i) };
		if key.kind != sys::ARG_STRING {
			return Err(Error::with_detail(
				sys::ERR_INTERNAL,
				"glowcap ABI returned a non-String Struct key".into(),
			));
		}
		// SAFETY: `ptr.add(i + 1)` is in range because `len` is even and `i` is even and below `len`, so `i + 1 < len`,
		// inside the entries the caller declares valid at `ptr`; the key and value arguments carry the borrowed views
		// that same contract declares live for the call, which `text_from_sys` and `arg_from_sys` read only during it
		// and return as owned values.
		entries.push(unsafe { (text_from_sys(key), decode_argument(&*ptr.add(i + 1), projection)?) });
	}
	Ok(entries)
}

#[cfg(feature = "async")]
unsafe fn bytes_from_sys(c: &sys::GlowcapArgument) -> Vec<u8> {
	// SAFETY: the caller's live-view contract is exactly `owned_from_view`'s.
	unsafe { owned_from_view(c.bytes, c.bytes_len) }
}

/// Lift a borrowed text view into one owned `String` with one copy. Going
/// through `bytes_from_sys` first paid a second allocation and copy per text
/// leaf, because `from_utf8_lossy` borrows valid UTF-8 and `into_owned` then
/// clones it. The C ABI already validated the text, so the borrowed arm is
/// the one that runs.
///
/// # Safety
/// As `owned_from_view`: a non-null `bytes` must point to `bytes_len`
/// readable bytes for the duration of the call.
#[cfg(feature = "async")]
unsafe fn text_from_sys(c: &sys::GlowcapArgument) -> String {
	if c.bytes.is_null() || c.bytes_len == 0 {
		return String::new();
	}
	// SAFETY: the caller declares the view live, and the guard above has already
	// taken the null and empty cases `from_raw_parts` refuses.
	String::from_utf8_lossy(unsafe { core::slice::from_raw_parts(c.bytes, c.bytes_len) }).into_owned()
}

/// Copy a borrowed C byte view (`ptr`, `len`) into an owned `Vec`, guarding the
/// null/empty case: `core::slice::from_raw_parts` requires a non-null pointer
/// even for `len == 0`, so a null `bytes` on a successful dequeue becomes an
/// empty `Vec` here rather than instant UB.
///
/// # Safety
/// When `ptr` is non-null and `len > 0`, it must point to `len` initialized,
/// readable bytes valid for the duration of the call.
#[cfg(any(feature = "async", feature = "tcp", feature = "inproc", feature = "onion"))]
pub(crate) unsafe fn owned_from_view(ptr: *const u8, len: usize) -> Vec<u8> {
	if ptr.is_null() || len == 0 {
		Vec::new()
	} else {
		// SAFETY: the caller declares `len` readable bytes at `ptr`, and the
		// arm above has taken the null and zero-length cases the doc names.
		unsafe { core::slice::from_raw_parts(ptr, len) }.to_vec()
	}
}

/// Project a borrowed C argument array into owned Rust values.
///
/// # Safety
/// `ptr` must point to `len` valid `GlowcapArgument`s (or be null) whose
/// borrowed views are live for the duration of the call.
#[cfg(feature = "async")]
pub(crate) unsafe fn decode_arguments(
	ptr: *const sys::GlowcapArgument,
	len: usize,
	projection: Projection<'_>,
) -> Result<Vec<Argument>> {
	if ptr.is_null() {
		return Ok(Vec::new());
	}
	// SAFETY: the caller declares `len` valid arguments at `ptr`, and the null
	// case returned above.
	(0..len)
		.map(|i| unsafe { decode_argument(&*ptr.add(i), projection) })
		.collect()
}

// Loam copies the value spine but the Call keeps every capability retain.
// Decode that distinction at the leaves without a second tree traversal.
#[cfg(feature = "loam")]
pub(crate) unsafe fn borrowed_argument(c: &sys::GlowcapArgument) -> Result<Argument> {
	// SAFETY: the caller keeps the call arena live throughout the copy.
	unsafe { decode_argument(c, Projection::Borrowed) }
}

#[cfg(feature = "loam")]
pub(crate) unsafe fn borrowed_arguments(ptr: *const sys::GlowcapArgument, len: usize) -> Result<Vec<Argument>> {
	// SAFETY: the caller keeps the invocation array and its views live throughout the copy.
	unsafe { decode_arguments(ptr, len, Projection::Borrowed) }
}

#[cfg(all(test, feature = "async"))]
mod tests {
	use super::*;
	use crate::SendArena;

	#[test]
	fn decoding_assigns_one_release_right_per_nested_occurrence() {
		let host = crate::Host::new_host();
		let shared = host.shared();
		let leaf = Argument::Reference(Ref::bare_id(7));
		let original = Argument::Struct(vec![("pair".into(), Argument::List(vec![leaf.clone(), leaf]))]);
		let mut arena = SendArena::default();
		let raw = arena.one(&original).unwrap();
		for projection in [Projection::Manual, Projection::Owned(&shared)] {
			// SAFETY: original and arena keep the whole tree live through the copy.
			let Argument::Struct(fields) = (unsafe { decode_argument(&raw, projection) }).unwrap() else {
				panic!("missing fields")
			};
			let [Argument::Reference(first), Argument::Reference(second)] = fields[0].1.as_list().unwrap() else {
				panic!("missing pair")
			};
			assert_eq!(first, second);
			for reference in [first, second] {
				assert_eq!(reference.is_tracked(), matches!(projection, Projection::Owned(_)));
				assert_eq!(reference.begin_release().unwrap().id, 7);
			}
		}
	}

	#[cfg(feature = "loam")]
	#[test]
	fn copying_a_call_argument_does_not_transfer_its_release_right() {
		let original = Argument::Struct(vec![("field".into(), Argument::Reference(Ref::bare_id(7)))]);
		let mut arena = SendArena::default();
		let raw = arena.one(&original).unwrap();
		// SAFETY: original and arena keep all views in raw alive through the copy.
		let copy = unsafe { borrowed_argument(&raw) }.unwrap();
		let Argument::Struct(fields) = copy else {
			panic!("missing fields")
		};
		let Argument::Reference(reference) = &fields[0].1 else {
			panic!("missing reference")
		};
		let host = crate::Host::new_host();
		assert_eq!(
			host.release(&reference.clone()).unwrap_err().kind(),
			crate::ErrorKind::InvalidArgument
		);
		assert_eq!(reference.live_id().unwrap(), 7);
	}

	#[test]
	fn released_occurrences_cannot_marshal_even_when_the_identity_has_another_retain() {
		let released = Ref::bare_id(7);
		let clone = released.clone();
		let retained = Ref::bare_id(7);
		released.begin_release().unwrap();
		assert!(clone.released());
		assert_eq!(clone, retained);
		assert_eq!(retained.to_sys().unwrap().id, 7);
		assert_eq!(
			clone.to_sys().err().expect("released clone refused").kind(),
			crate::ErrorKind::InvalidArgument
		);

		let reference = Argument::Reference(clone);
		for value in [
			reference.clone(),
			Argument::List(vec![reference.clone()]),
			Argument::Set(vec![reference.clone()]),
			Argument::Tagged {
				tag: "held".into(),
				value: vec![reference.clone()],
			},
			Argument::Struct(vec![("held".into(), reference)]),
		] {
			assert_eq!(
				SendArena::default()
					.one(&value)
					.map_err(crate::Error::from)
					.err()
					.expect("nested released clone refused")
					.kind(),
				crate::ErrorKind::InvalidArgument
			);
		}
	}
}
