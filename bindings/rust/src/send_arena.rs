//! The C argument tree one send or tell call lends the Host, and the
//! promise retains minted for it.

use crate::value::Argument;
use crate::{Error, Result, sys};

/// Owns nested C argument arrays for the duration of one send call. The leaf
/// byte pointers borrow the source [`Argument`]'s own heap payloads (a
/// `String`/`Vec` buffer is address-stable when the enum value moves), so the
/// marshalled tree stays valid as long as the source value and this arena both
/// live.
#[derive(Default)]
pub(crate) struct SendArena {
	boxes: Vec<Box<[sys::GlowcapArgument]>>,
	/// The Host a promise argument is minted through; the default arena has
	/// none and refuses a promise.
	host: Option<std::rc::Rc<crate::host::HostShared>>,
	/// The capability retains minted for promise arguments, given back when
	/// the arena drops: the Host's queue holds its own retain once the call is
	/// admitted, and a refused call left nothing that needs them.
	minted: Vec<u64>,
}

impl SendArena {
	/// An arena whose promise arguments are minted through `host`.
	pub(crate) fn for_host(host: &std::rc::Rc<crate::host::HostShared>) -> Self {
		Self {
			boxes: Vec::new(),
			host: Some(std::rc::Rc::clone(host)),
			minted: Vec::new(),
		}
	}

	/// What a promise passes as (ADR-0068): the capability its Host mints for
	/// the vow, in whatever state the vow is in while the promise lives, one
	/// application retain the arena gives back on drop. Refused before any FFI
	/// call when the arena has no Host or the promise is await-only, refused,
	/// or another Host's.
	fn lower_promise(&mut self, promise: &crate::PromiseArgument) -> Result<sys::GlowcapReference> {
		let Some(host) = &self.host else {
			return Err(Error::with_detail(
				sys::ERR_UNSUPPORTED_VALUE,
				"a promise is passable only as a send or tell argument".to_string(),
			));
		};
		let reference = promise.mint(host)?;
		self.minted.push(reference.id);
		Ok(reference)
	}

	/// The C views of `args`, every promise among them minted through the Host.
	pub(crate) fn build(&mut self, args: &[Argument]) -> Result<(*const sys::GlowcapArgument, usize)> {
		if args.is_empty() {
			return Ok((core::ptr::null(), 0));
		}
		let mut out = Vec::with_capacity(args.len());
		for a in args {
			out.push(self.one(a)?);
		}
		let boxed = out.into_boxed_slice();
		let ptr = boxed.as_ptr();
		let len = boxed.len();
		self.boxes.push(boxed);
		Ok((ptr, len))
	}

	pub(crate) fn one(&mut self, a: &Argument) -> Result<sys::GlowcapArgument> {
		// SAFETY: `GlowcapArgument` is a plain C struct of integers, a float, null-able pointers, and a
		// `GlowcapReference` holding one integer; all-zero is a valid value (null views, zero lengths), and the arms
		// below set the kind and the fields it uses before the value is returned.
		let mut c: sys::GlowcapArgument = unsafe { core::mem::zeroed() };
		match a {
			Argument::Integer(v) => {
				c.kind = sys::ARG_INTEGER;
				c.integer = *v;
			}
			Argument::Float(v) => {
				c.kind = sys::ARG_FLOAT64;
				c.float64 = *v;
			}
			Argument::Boolean(v) => {
				c.kind = sys::ARG_BOOLEAN;
				c.boolean = u32::from(*v);
			}
			Argument::Bytes(b) => set_bytes(&mut c, sys::ARG_BYTES, b),
			Argument::String(s) => set_bytes(&mut c, sys::ARG_STRING, s.as_bytes()),
			Argument::Symbol(s) => set_bytes(&mut c, sys::ARG_SYMBOL, s.as_bytes()),
			Argument::Error(message) => set_bytes(&mut c, sys::ARG_ERROR, message.as_bytes()),
			Argument::Void => c.kind = sys::ARG_VOID,
			Argument::Reference(r) => {
				c.kind = sys::ARG_REFERENCE;
				c.reference = r.to_sys()?;
			}
			Argument::Promise(promise) => {
				c.kind = sys::ARG_REFERENCE;
				c.reference = self.lower_promise(promise)?;
			}
			Argument::List(items) => {
				c.kind = sys::ARG_LIST;
				let (ptr, len) = self.build(items)?;
				c.items = ptr;
				c.items_len = len;
			}
			Argument::Set(items) => {
				c.kind = sys::ARG_SET;
				let (ptr, len) = self.build(items)?;
				c.items = ptr;
				c.items_len = len;
			}
			Argument::Tagged { tag, value } => {
				c.kind = sys::ARG_TAGGED;
				c.bytes = tag.as_ptr();
				c.bytes_len = tag.len();
				let (ptr, len) = self.build(value)?;
				c.items = ptr;
				c.items_len = len;
			}
			Argument::Keyword(s) => set_bytes(&mut c, sys::ARG_KEYWORD, s.as_bytes()),
			Argument::BigInteger { negative, digits } => {
				set_bytes(&mut c, sys::ARG_BIG_INTEGER, digits.as_bytes());
				c.boolean = u32::from(*negative);
			}
			Argument::Integers(words) => {
				c.kind = sys::ARG_INTEGERS;
				if !words.is_empty() {
					c.bytes = words.as_ptr().cast::<u8>();
					c.bytes_len = core::mem::size_of_val(words.as_slice());
				}
			}
			Argument::Struct(entries) => {
				c.kind = sys::ARG_STRUCT;
				let mut flat = Vec::with_capacity(entries.len() * 2);
				for (key, value) in entries {
					// SAFETY: as the `GlowcapArgument` zeroed in `one` above; `set_bytes` fills the String kind and
					// byte view on the next line before the value is read.
					let mut key_arg: sys::GlowcapArgument = unsafe { core::mem::zeroed() };
					set_bytes(&mut key_arg, sys::ARG_STRING, key.as_bytes());
					flat.push(key_arg);
					flat.push(self.one(value)?);
				}
				let boxed = flat.into_boxed_slice();
				c.items = boxed.as_ptr();
				c.items_len = boxed.len();
				self.boxes.push(boxed);
			}
		}
		Ok(c)
	}
}

impl Drop for SendArena {
	fn drop(&mut self) {
		if let Some(host) = self.host.as_ref().filter(|_| !self.minted.is_empty()) {
			host.gc_pending.borrow_mut().extend(self.minted.drain(..));
			crate::gc::release_parked(host);
		}
	}
}

// A Rust slice's pointer is non-null even at length zero (`NonNull`'s dangling
// stand-in), so even an empty payload marshals as a non-null ptr + 0.
fn set_bytes(c: &mut sys::GlowcapArgument, kind: u32, b: &[u8]) {
	c.kind = kind;
	c.bytes = b.as_ptr();
	c.bytes_len = b.len();
}
