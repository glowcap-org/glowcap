//! The C argument tree one send or tell call lends the Host, and the
//! promise retains minted for it.

use crate::sys::GlowcapArgument as Raw;
use crate::value::Argument;
use crate::{Error, Result, sys};

/// One send or reply owns one contiguous descriptor tree. Count the slots
/// before minting promises, then fill disjoint slices without resizing.
/// Moving the arena into the reply slot leaves the descriptors in place.
/// Leaf bytes still borrow the source arguments.
#[derive(Default)]
pub(crate) struct SendArena {
	descriptors: Vec<Raw>,
	/// The Host a promise argument is minted through; the default arena has
	/// none and refuses a promise.
	host: Option<std::rc::Rc<crate::host::HostShared>>,
	/// The capability retains minted for promise arguments, given back when
	/// the arena drops: the Host's queue holds its own retain once the call is
	/// admitted, and a refused call left nothing that needs them.
	minted: Vec<u64>,
}

#[derive(Debug)]
pub(crate) enum ProjectionError {
	TooDeep,
	Refused(Error),
}

impl From<Error> for ProjectionError {
	fn from(error: Error) -> Self {
		Self::Refused(error)
	}
}

impl From<ProjectionError> for Error {
	fn from(error: ProjectionError) -> Self {
		match error {
			ProjectionError::TooDeep => {
				Error::with_detail(sys::ERR_INVALID_ARGUMENT, "C argument: ValueTooDeep".into())
			}
			ProjectionError::Refused(error) => error,
		}
	}
}

impl SendArena {
	/// An arena whose promise arguments are minted through `host`.
	pub(crate) fn for_host(host: &std::rc::Rc<crate::host::HostShared>) -> Self {
		Self {
			descriptors: Vec::new(),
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
		let reference = promise.mint(self.promise_host()?)?;
		self.minted.push(reference.id);
		Ok(reference)
	}

	fn promise_host(&self) -> Result<&std::rc::Rc<crate::host::HostShared>> {
		self.host.as_ref().ok_or_else(|| {
			Error::with_detail(
				sys::ERR_UNSUPPORTED_VALUE,
				"a promise is passable only as a send or tell argument".to_string(),
			)
		})
	}

	// Count in argument order before allocating or minting. Each descriptor
	// corresponds to a distinct owned argument or key. The same immutable
	// tree is projected below, so only this walk needs to check depth.
	fn count(&self, args: &[Argument], depth: usize) -> core::result::Result<usize, ProjectionError> {
		let mut slots = args.len();
		for arg in args {
			slots += self.children(arg, depth)?;
		}
		Ok(slots)
	}

	fn struct_slots(
		&self,
		entries: &[(String, Argument)],
		depth: usize,
	) -> core::result::Result<usize, ProjectionError> {
		entries.iter().try_fold(2 * entries.len(), |slots, (_, value)| {
			Ok(slots + self.children(value, depth)?)
		})
	}

	#[inline(always)]
	fn children(&self, a: &Argument, depth: usize) -> core::result::Result<usize, ProjectionError> {
		let next = || {
			if depth < crate::abi_constants_gen::MAX_VALUE_DEPTH {
				Ok(depth + 1)
			} else {
				Err(ProjectionError::TooDeep)
			}
		};
		match a {
			Argument::List(items) | Argument::Set(items) | Argument::Tagged { value: items, .. } => {
				self.count(items, next()?)
			}
			Argument::Struct(entries) => self.struct_slots(entries, next()?),
			Argument::Integers(_) => next().map(|_| 0),
			Argument::Reference(r) => r.live_id().map(|_| 0).map_err(ProjectionError::Refused),
			Argument::Promise(p) => p
				.far_vow(self.promise_host()?)
				.map(|_| 0)
				.map_err(ProjectionError::Refused),
			Argument::Integer(_)
			| Argument::Float(_)
			| Argument::Boolean(_)
			| Argument::Bytes(_)
			| Argument::String(_)
			| Argument::Symbol(_)
			| Argument::Error(_)
			| Argument::Void
			| Argument::Keyword(_)
			| Argument::BigInteger { .. } => Ok(0),
		}
	}

	/// The C views of `args`, every promise among them minted through the Host.
	// Callers start with a fresh arena. Let the compiler discard the old-buffer drop.
	#[inline(always)]
	pub(crate) fn build(&mut self, args: &[Argument]) -> Result<(*const sys::GlowcapArgument, usize)> {
		let mut storage = storage(self.count(args, 0)?)?;
		let view = self.write(args, &mut storage.as_mut_slice())?;
		self.descriptors = storage;
		Ok(view)
	}

	pub(crate) fn one(&mut self, a: &Argument) -> core::result::Result<Raw, ProjectionError> {
		let mut storage = storage(self.children(a, 0)?)?;
		let mut view = empty();
		self.project(a, &mut view, &mut storage.as_mut_slice())?;
		self.descriptors = storage;
		Ok(view)
	}

	fn write(&mut self, args: &[Argument], remaining: &mut &mut [Raw]) -> Result<(*const Raw, usize)> {
		if args.is_empty() {
			return Ok((core::ptr::null(), 0));
		}
		let out = take(remaining, args.len());
		for (slot, a) in out.iter_mut().zip(args) {
			self.project(a, slot, remaining)?;
		}
		Ok((out.as_ptr(), out.len()))
	}

	// Keep scalar projection in the sibling loop. Containers recurse through write and write_struct.
	#[inline(always)]
	fn project(&mut self, a: &Argument, c: &mut Raw, remaining: &mut &mut [Raw]) -> Result<()> {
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
			Argument::Bytes(b) => set_bytes(c, sys::ARG_BYTES, b),
			Argument::String(s) => set_bytes(c, sys::ARG_STRING, s.as_bytes()),
			Argument::Symbol(s) => set_bytes(c, sys::ARG_SYMBOL, s.as_bytes()),
			Argument::Error(message) => set_bytes(c, sys::ARG_ERROR, message.as_bytes()),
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
				(c.items, c.items_len) = self.write(items, remaining)?;
			}
			Argument::Set(items) => {
				c.kind = sys::ARG_SET;
				(c.items, c.items_len) = self.write(items, remaining)?;
			}
			Argument::Tagged { tag, value } => {
				c.kind = sys::ARG_TAGGED;
				c.bytes = tag.as_ptr();
				c.bytes_len = tag.len();
				(c.items, c.items_len) = self.write(value, remaining)?;
			}
			Argument::Keyword(s) => set_bytes(c, sys::ARG_KEYWORD, s.as_bytes()),
			Argument::BigInteger { negative, digits } => {
				set_bytes(c, sys::ARG_BIG_INTEGER, digits.as_bytes());
				c.boolean = u32::from(*negative);
			}
			Argument::Integers(words) => {
				c.kind = sys::ARG_INTEGERS;
				if !words.is_empty() {
					c.bytes = words.as_ptr().cast::<u8>();
					c.bytes_len = core::mem::size_of_val(words.as_slice());
				}
			}
			Argument::Struct(entries) => self.write_struct(entries, c, remaining)?,
		}
		Ok(())
	}

	fn write_struct(&mut self, entries: &[(String, Argument)], c: &mut Raw, remaining: &mut &mut [Raw]) -> Result<()> {
		c.kind = sys::ARG_STRUCT;
		let flat = take(remaining, entries.len() * 2);
		let (pairs, _) = flat.as_chunks_mut::<2>();
		for ([name, item], (key, value)) in pairs.iter_mut().zip(entries) {
			set_bytes(name, sys::ARG_STRING, key.as_bytes());
			self.project(value, item, remaining)?;
		}
		c.items = flat.as_ptr();
		c.items_len = flat.len();
		Ok(())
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

fn storage(len: usize) -> Result<Vec<Raw>> {
	let mut slots = crate::value::descriptor_buffer(len)?;
	slots.resize_with(len, empty);
	Ok(slots)
}

// Claim the siblings together before descending so every child list is contiguous.
fn take<'a>(remaining: &mut &'a mut [Raw], n: usize) -> &'a mut [Raw] {
	let (out, rest) = core::mem::take(remaining).split_at_mut(n);
	*remaining = rest;
	out
}
fn empty() -> Raw {
	// SAFETY: the C descriptor contains only numbers and nullable pointers.
	unsafe { core::mem::zeroed() }
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::value::{Projection, decode_arguments};

	#[test]
	fn one_descriptor_buffer_survives_moving_the_reply_owner() {
		for width in [0, 1, 4, 16, 64] {
			let args: Vec<_> = (0..width)
				.map(|i| {
					Argument::Struct(vec![
						(
							"key".into(),
							Argument::List(vec![Argument::Integer(i), Argument::Set(vec![])]),
						),
						(
							"tag".into(),
							Argument::Tagged {
								tag: "label".into(),
								value: vec![Argument::String(i.to_string())],
							},
						),
					])
				})
				.collect();
			let mut arena = SendArena::default();
			let (ptr, len) = arena.build(&args).unwrap();
			let (args, arena) = core::hint::black_box((args, arena));
			assert_eq!(arena.descriptors.len(), 8 * args.len());
			assert_eq!(len, args.len());
			assert_eq!(ptr.is_null(), args.is_empty());
			// SAFETY: the moved arena owns the descriptors and args owns their leaf bytes through decoding.
			let copy = unsafe { decode_arguments(ptr, len, Projection::Manual) }.unwrap();
			assert_eq!(copy, args);
		}
	}

	#[test]
	fn descriptor_preflight_respects_depth_and_refusal_order() {
		let nest = |leaf, depth| (0..depth).fold(leaf, |value, _| Argument::List(vec![value]));
		let limit = crate::abi_constants_gen::MAX_VALUE_DEPTH;
		let mut arena = SendArena::default();
		let valid = nest(Argument::Void, limit);
		arena.one(&valid).unwrap();
		arena.build(core::slice::from_ref(&valid)).unwrap();
		for container in [
			Argument::List(vec![]),
			Argument::Set(vec![]),
			Argument::Struct(vec![]),
			Argument::Tagged {
				tag: "t".into(),
				value: vec![],
			},
			Argument::Integers(vec![]),
		] {
			let deep = nest(container, limit);
			assert!(matches!(arena.one(&deep), Err(ProjectionError::TooDeep)));
			assert_eq!(
				arena.build(core::slice::from_ref(&deep)).unwrap_err().code,
				sys::ERR_INVALID_ARGUMENT
			);
		}
		let reference = crate::Ref::bare_id(1);
		reference.begin_release().unwrap();
		let args = [Argument::Reference(reference), nest(Argument::Void, limit + 1)];
		let error = arena.build(&args).unwrap_err();
		assert_eq!(error.message(), arena.build(&args[..1]).unwrap_err().message());
	}
}
