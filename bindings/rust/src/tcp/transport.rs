//! The blocking TCP transport (the `tcp` feature).
//!
//! This module wraps `libglowcap_net_transport_tcp`: the `glowcap_tcp_*`
//! archive that the `tcp` Cargo feature links. It is the
//! frame-shuttle layer one step below the async [`Session`](crate::Session):
//! a [`Netlayer`] owns the blocking-TCP I/O backend, [`Netlayer::listen`] /
//! [`Netlayer::connect`] bind and dial, and a [`Connection`] reads and writes one
//! whole CapTP frame at a time. The frame methods block.
//!
//! Errors from a `glowcap_tcp_*` call route through the transport archive's own
//! thread-local last-error (`glowcap_tcp_last_error`),
//! never the ocapn family's [`last_error`](crate::last_error).

use crate::error_slot::error_slot;
use crate::sys::tcp as ffi;
use crate::{Codec, Result};
use core::marker::PhantomData;

/// TCP keepalive window. Every field is required when enabled.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Keepalive {
	pub idle_seconds: u32,
	pub interval_seconds: u32,
	pub count: u32,
}

/// Policy for one TCP stream. `None` at an operation inherits the provider's
/// value. `Some(StreamOptions::default())` explicitly disables keepalive.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct StreamOptions {
	pub keepalive: Option<Keepalive>,
}

/// The TCP profiles a provider registers.
///
/// A set is built only from the named constants and [`Profiles::with`], so an
/// empty set or an unknown profile cannot be represented. Naming a profile
/// twice is harmless. A runtime whose set lacks a profile refuses a locator of
/// that profile with `ErrorKind::InvalidArgument` and the
/// `RouteFailure::TransportUnavailable` cause. Other providers in the same
/// runtime still dial their own transports.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Profiles(u32);

impl Profiles {
	/// Plain `tcp`, which is cleartext.
	pub const TCP: Profiles = Profiles(ffi::TCP_PROFILE_TCP);
	/// `clear-keyed-tcp`, which is cleartext.
	pub const CLEAR_KEYED_TCP: Profiles = Profiles(ffi::TCP_PROFILE_CLEAR_KEYED_TCP);
	/// `noise-tcp`, which seals the session.
	pub const NOISE_TCP: Profiles = Profiles(ffi::TCP_PROFILE_NOISE_TCP);
	/// Every profile the package serves, including both cleartext ones.
	pub const ALL: Profiles = Profiles(ffi::TCP_PROFILES_ALL);

	/// The profiles in either set.
	pub const fn with(self, other: Profiles) -> Profiles {
		Profiles(self.0 | other.0)
	}
}

impl Default for Profiles {
	/// The sealed profile alone. Cleartext profiles are explicit opt-ins.
	fn default() -> Self {
		Profiles::NOISE_TCP
	}
}

/// Defaults inherited by every stream in the TCP provider package, and the
/// profiles it registers (`noise-tcp` alone by default). The raw
/// [`Netlayer::listen`] and [`Netlayer::connect`] verbs are plain `tcp` and
/// independent of the set.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Config {
	pub stream: StreamOptions,
	pub profiles: Profiles,
}

impl StreamOptions {
	fn to_c(self) -> ffi::GlowcapTcpStreamOptions {
		match self.keepalive {
			Some(value) => ffi::GlowcapTcpStreamOptions {
				keepalive_idle_sec: value.idle_seconds,
				keepalive_interval_sec: value.interval_seconds,
				keepalive_count: value.count,
			},
			None => ffi::GlowcapTcpStreamOptions::default(),
		}
	}
}

impl Config {
	fn to_c(self) -> ffi::GlowcapTcpConfig {
		ffi::GlowcapTcpConfig {
			stream: self.stream.to_c(),
			profiles: self.profiles.0,
		}
	}
}

/// Typed per-operation TCP policy for [`crate::Runtime::connect`].
///
/// `None` in [`crate::ConnectOptions`] inherits the provider's configured
/// [`Config::stream`] value. Supplying `OperationOptions::default()` is an
/// explicit all-zero override that disables keepalive for this operation.
#[cfg(feature = "async")]
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct OperationOptions {
	stream: ffi::GlowcapTcpStreamOptions,
}

#[cfg(feature = "async")]
const _: () = {
	use core::mem::{offset_of, size_of};
	assert!(size_of::<OperationOptions>() == ffi::GLOWCAP_TCP_OPERATION_OPTIONS_SIZE);
	assert!(offset_of!(OperationOptions, stream) == ffi::GLOWCAP_TCP_OPERATION_OPTIONS_STREAM_OFF);
};

#[cfg(feature = "async")]
impl OperationOptions {
	/// Override the provider with an explicit keepalive policy.
	pub fn with_keepalive(keepalive: Keepalive) -> Self {
		Self {
			stream: StreamOptions {
				keepalive: Some(keepalive),
			}
			.to_c(),
		}
	}

	fn bytes(&self) -> &[u8] {
		// SAFETY: `OperationOptions` is `#[repr(C)]` around one `GlowcapTcpStreamOptions`, three `u32`s with no padding
		// (its size is asserted equal to the header's `GLOWCAP_TCP_OPERATION_OPTIONS_SIZE`), so all `size_of::<Self>()`
		// bytes are initialized; `self` is borrowed for the returned slice's lifetime.
		unsafe { core::slice::from_raw_parts(self as *const Self as *const u8, core::mem::size_of::<Self>()) }
	}
}

#[cfg(feature = "async")]
impl crate::TransportOperationOptions for OperationOptions {
	fn transports(&self) -> &'static [&'static str] {
		&[
			crate::TRANSPORT_TCP,
			crate::TRANSPORT_CLEAR_KEYED_TCP,
			crate::TRANSPORT_NOISE_TCP,
		]
	}

	fn as_bytes(&self) -> &[u8] {
		self.bytes()
	}
}

#[cfg(all(test, feature = "async"))]
mod operation_options_tests {
	use super::*;
	use crate::{HintWireForm, Locator, tcp::locator};

	#[test]
	fn options_are_typed_and_borrowed_for_the_dial() {
		let tcp_options = OperationOptions::with_keepalive(Keepalive {
			idle_seconds: 30,
			interval_seconds: 10,
			count: 3,
		});
		let options = crate::ConnectOptions::default().with_transport(&tcp_options);
		let bytes = options
			.transport_options(&locator("127.0.0.1", 9))
			.unwrap()
			.expect("TCP options should produce one opaque operation payload");
		assert_eq!(bytes.len(), ffi::GLOWCAP_TCP_OPERATION_OPTIONS_SIZE);
	}

	#[test]
	fn options_reject_a_non_tcp_locator() {
		let tcp_options = OperationOptions::default();
		let options = crate::ConnectOptions::default().with_transport(&tcp_options);
		let locator = Locator {
			transport: crate::TRANSPORT_IROH.to_string(),
			designator: "node".to_string(),
			hints: Default::default(),
			hint_wire_form: HintWireForm::BooleanFalse,
		};
		assert!(options.transport_options(&locator).is_err());
	}
}

/// Install the TCP provider package for `config.profiles` through the FFI driver.
#[cfg(feature = "async")]
pub(crate) fn ensure_loop_provider(lp: &crate::driver_loop::LoopShared, config: Config) -> Result<()> {
	let netlayer = Netlayer::new(config)?;
	lp.add_provider(netlayer.transport_provider()?)
}

/// Configure this archive's TCP provider package for `config.profiles`, for a
/// generic [`crate::Runtime::connect`] operation.
#[cfg(feature = "async")]
pub fn provider(config: Config) -> crate::driver_loop::Provider {
	crate::driver_loop::Provider::new(move |lp| async move { ensure_loop_provider(&lp, config) })
}

error_slot!(
	// Like the core `check`, but for `glowcap_tcp_*` calls: snapshot the TCP
	// transport's own thread-local last-error rather than the unrelated
	// ocapn-family one.
	fn check_tcp;
	fn tcp_last_error;
	ffi::glowcap_tcp_last_error
);

fn require_archive() -> Result<()> {
	crate::require_archive_fingerprint(
		"tcp",
		// SAFETY: this fingerprint query takes no arguments and returns a constant.
		unsafe { ffi::glowcap_tcp_archive_fingerprint() },
		crate::abi_constants::TCP_ARCHIVE_FINGERPRINT,
	)
}

/// Owns the blocking-TCP I/O backend, on the library-owned allocator.
/// Connections and listeners borrow it (via `&self`), so the borrow checker
/// rejects a [`Connection`] or [`Listener`] that outlives the netlayer that
/// produced it.
///
/// A connection cannot outlive the netlayer that produced it:
///
/// ```compile_fail
/// use glowcap::{Codec, tcp::Netlayer};
/// let _conn = {
///     let netlayer = Netlayer::new(Default::default()).unwrap();
///     netlayer.connect("127.0.0.1", 1, None, Codec::Syrup, 4096).unwrap()
/// }; // netlayer is dropped here, so the borrow checker rejects keeping the conn.
/// ```
pub struct Netlayer {
	raw: *mut ffi::GlowcapTcpNetlayer,
}

impl Netlayer {
	pub fn new(config: Config) -> Result<Netlayer> {
		require_archive()?;
		let mut raw: *mut ffi::GlowcapTcpNetlayer = core::ptr::null_mut();
		let config = config.to_c();
		// SAFETY: `config` is a local `GlowcapTcpConfig` borrowed for the call; `raw` is an out-parameter the callee
		// fills with the new netlayer handle.
		check_tcp(unsafe { ffi::glowcap_tcp_netlayer_new(&config, &mut raw) })?;
		Ok(Netlayer { raw })
	}

	/// Borrow this netlayer's provider package for its configured profiles. The
	/// driver acquires its own lease during registration.
	#[cfg(feature = "async")]
	pub(crate) fn transport_provider(&self) -> Result<crate::driver_loop::ProviderPackage<'_>> {
		// SAFETY: `GlowcapTransportProvider` is a plain C struct of integers, null pointers, and `Option` function
		// pointers; all-zero is a valid value, and the callee fills it before it is read.
		let mut package: crate::sys::GlowcapTransportProvider = unsafe { core::mem::zeroed() };
		// SAFETY: `self.raw` is this `Netlayer`'s handle from `glowcap_tcp_netlayer_new`, released only by its `Drop`;
		// `package` is an out-parameter the callee fills, and the returned `ProviderPackage<'_>` borrows this netlayer.
		check_tcp(unsafe { ffi::glowcap_tcp_transport_provider(self.raw, &mut package) })?;
		Ok(crate::driver_loop::ProviderPackage {
			package,
			_owner: PhantomData,
		})
	}

	/// Bind and listen on plain `tcp` at `bind_host:port` (port 0 = OS-chosen).
	/// The returned listener borrows this netlayer and cannot outlive it.
	pub fn listen(&self, bind_host: &str, port: u16) -> Result<Listener<'_>> {
		let mut raw: *mut ffi::GlowcapTcpListener = core::ptr::null_mut();
		// SAFETY: `self.raw` is this `Netlayer`'s handle from `glowcap_tcp_netlayer_new`, released only by its `Drop`;
		// `bind_host` is a borrowed `str` whose pointer and length stay live for the call; `raw` is an out-parameter
		// the callee fills.
		check_tcp(unsafe { ffi::glowcap_tcp_listen(self.raw, bind_host.as_ptr(), bind_host.len(), port, &mut raw) })?;
		Ok(Listener { raw, _nl: PhantomData })
	}

	/// Connect over plain `tcp` to `host:port`, framing on `codec` with an
	/// inbound cap of `max_frame_bytes`. The returned connection borrows this
	/// netlayer and cannot outlive it.
	pub fn connect(
		&self,
		host: &str,
		port: u16,
		options: Option<StreamOptions>,
		codec: Codec,
		max_frame_bytes: usize,
	) -> Result<Connection<'_>> {
		let mut raw: *mut ffi::GlowcapTcpConn = core::ptr::null_mut();
		let options = options.map(StreamOptions::to_c);
		// SAFETY: `self.raw` is this `Netlayer`'s handle from `glowcap_tcp_netlayer_new`, released only by its `Drop`;
		// `host` is a borrowed `str` whose pointer and length stay live for the call; `options` (when `Some`) is a
		// local `GlowcapTcpStreamOptions` borrowed for the call, else null; `raw` is an out-parameter the callee fills,
		// and the null error buffer with length zero asks for no error text.
		check_tcp(unsafe {
			ffi::glowcap_tcp_connect(
				self.raw,
				host.as_ptr(),
				host.len(),
				port,
				options.as_ref().map_or(core::ptr::null(), |value| value),
				codec.to_c(),
				max_frame_bytes,
				&mut raw,
				core::ptr::null_mut(),
				0,
				core::ptr::null_mut(),
			)
		})?;
		Ok(Connection { raw, _nl: PhantomData })
	}
}

impl Drop for Netlayer {
	fn drop(&mut self) {
		// SAFETY: `self.raw` is this `Netlayer`'s handle from `glowcap_tcp_netlayer_new`, released only by its `Drop`,
		// so the release runs once after every borrowing `Listener` and `Connection` is gone.
		unsafe { ffi::glowcap_tcp_netlayer_release(self.raw) };
	}
}

/// A bound listener. Released on drop. Borrows the [`Netlayer`] it came from, so
/// the netlayer outlives every accepted connection.
pub struct Listener<'a> {
	raw: *mut ffi::GlowcapTcpListener,
	_nl: PhantomData<&'a ()>,
}

impl Listener<'_> {
	/// The OS-resolved local port (useful after binding to port 0).
	pub fn port(&self) -> Result<u16> {
		let mut port: u16 = 0;
		// SAFETY: `self.raw` is this `Listener`'s handle from `Netlayer::listen`, released only by its `Drop`; its `'a`
		// borrow keeps the netlayer alive; `port` is an out-parameter the callee writes.
		check_tcp(unsafe { ffi::glowcap_tcp_listener_port(self.raw, &mut port) })?;
		Ok(port)
	}

	/// Return the borrowed listening descriptor for reactor integration.
	/// The listener owns it. Callers must not close it or retain it after drop.
	pub fn readiness_fd(&self) -> Result<i32> {
		let mut fd: i32 = -1;
		// SAFETY: `self.raw` is this `Listener`'s handle from `Netlayer::listen`, released only by its `Drop`; its `'a`
		// borrow keeps the netlayer alive; `fd` is an out-parameter the callee writes; the listener keeps owning the
		// descriptor.
		check_tcp(unsafe { ffi::glowcap_tcp_listener_readiness_fd(self.raw, &mut fd) })?;
		Ok(fd)
	}

	/// A handle another thread uses to interrupt a blocked [`Listener::accept`].
	pub fn shutdown_handle(&self) -> ListenerShutdown<'_> {
		// SAFETY: the returned lifetime borrows this listener and prevents release.
		unsafe { ListenerShutdown::borrowed(self.raw) }
	}

	/// Block for a client connection. The returned connection borrows this
	/// listener (and thus the netlayer) and cannot outlive it.
	pub fn accept(
		&self,
		options: Option<StreamOptions>,
		codec: Codec,
		max_frame_bytes: usize,
	) -> Result<Connection<'_>> {
		let mut raw: *mut ffi::GlowcapTcpConn = core::ptr::null_mut();
		let options = options.map(StreamOptions::to_c);
		// SAFETY: `self.raw` is this `Listener`'s handle from `Netlayer::listen`, released only by its `Drop`; its `'a`
		// borrow keeps the netlayer alive; `options` (when `Some`) is a local `GlowcapTcpStreamOptions` borrowed for
		// the call, else null; `raw` is an out-parameter the callee fills, and the null error buffer with length zero
		// asks for no error text.
		check_tcp(unsafe {
			ffi::glowcap_tcp_accept(
				self.raw,
				options.as_ref().map_or(core::ptr::null(), |value| value),
				codec.to_c(),
				max_frame_bytes,
				&mut raw,
				core::ptr::null_mut(),
				0,
				core::ptr::null_mut(),
			)
		})?;
		Ok(Connection { raw, _nl: PhantomData })
	}
}

// SAFETY: a `Listener` owns a self-contained payload, its own listening socket
// plus a copy of the netlayer's allocator, and shares no per-handle mutable
// state with the netlayer or sibling handles, so moving it to the accepting
// thread and calling `accept` there touches only its own state. The two pieces
// it does share with the netlayer are both thread-safe: the allocator
// (`std.heap.smp_allocator`) and the netlayer's `std.Io.Threaded` backend,
// which tolerates the concurrent blocking calls a borrowed handle on one thread
// makes while the netlayer is used on the origin. Borrowing the netlayer keeps
// it non-`'static`, so callers move it into a scoped thread.
unsafe impl Send for Listener<'_> {}

/// Interrupts a blocked [`Listener::accept`] from another thread. It borrows
/// the listener, so the listener stays alive until every handle is gone.
/// `shutdown` cannot fail.
pub type ListenerShutdown<'l> = crate::shutdown::ShutdownHandle<'l, ffi::GlowcapTcpListener>;

// SAFETY: the C shutdown entry is idempotent, permits concurrent operations,
// and leaves release to the owner.
unsafe impl crate::shutdown::Target for ffi::GlowcapTcpListener {
	type Output = ();

	unsafe fn shutdown(raw: *mut Self) -> Self::Output {
		// SAFETY: the caller holds the owner alive for this shutdown call.
		unsafe { ffi::glowcap_tcp_listener_shutdown(raw) }
	}
}

impl Drop for Listener<'_> {
	fn drop(&mut self) {
		// SAFETY: `self.raw` is this `Listener`'s handle from `Netlayer::listen`, released only by its `Drop`; its `'a`
		// borrow keeps the netlayer alive, and the netlayer outlives it.
		unsafe { ffi::glowcap_tcp_listener_release(self.raw) };
	}
}

/// A blocking TCP connection, the `glowcap_tcp_*` frame shuttle, one
/// layer below [`Session`](crate::Session). Closed on drop. The frame
/// methods block. Borrows the [`Netlayer`] (or [`Listener`]) it came from, so
/// that backend outlives it.
pub struct Connection<'a> {
	raw: *mut ffi::GlowcapTcpConn,
	_nl: PhantomData<&'a ()>,
}

impl Connection<'_> {
	/// Seal this connection and interrupt blocking frame operations. Drop then
	/// releases its storage after callers have joined their operation threads.
	pub fn shutdown(&self) -> Result<()> {
		// SAFETY: `self.raw` is this `Connection`'s handle from `connect` or `accept`, released only by its `Drop`; its
		// `'a` borrow keeps the backend alive.
		check_tcp(unsafe { ffi::glowcap_tcp_conn_shutdown(self.raw) })
	}

	/// A handle another thread uses to interrupt a blocked [`Connection::read_frame`]
	/// or [`Connection::write_frame`]. It borrows this connection, so the
	/// connection cannot be moved or dropped while the handle lives.
	pub fn shutdown_handle(&self) -> ConnectionShutdown<'_> {
		// SAFETY: the handle's shared borrow of this connection prevents its release.
		unsafe { ConnectionShutdown::borrowed(self.raw) }
	}

	/// Close explicitly, reporting a shutdown failure to the caller. FFI
	/// storage is released as this value is consumed. A release-only refusal is
	/// retained by the process diagnostic fallback because `Drop` has no caller.
	pub fn close(self) -> Result<()> {
		self.shutdown()
	}

	/// Block for one whole frame. [`ErrorKind::Closed`](crate::ErrorKind::Closed)
	/// reports a clean EOF.
	pub fn read_frame(&self) -> Result<Vec<u8>> {
		// SAFETY: `GlowcapManagedFrame` is a plain C struct of integers, null pointers, and an `Option` function
		// pointer; all-zero is a valid value, and the callee fills it before it is read.
		let mut frame: crate::sys::GlowcapManagedFrame = unsafe { core::mem::zeroed() };
		// SAFETY: `self.raw` is this `Connection`'s handle from `connect` or `accept`, released only by its `Drop`; its
		// `'a` borrow keeps the backend alive; `frame` is an out-parameter the callee fills, and the null error buffer
		// with length zero asks for no error text.
		check_tcp(unsafe {
			ffi::glowcap_tcp_conn_read_frame(self.raw, &mut frame, core::ptr::null_mut(), 0, core::ptr::null_mut())
		})?;
		// SAFETY: on success `read_frame` filled `frame.bytes` and `frame.len` with a view the frame owns until
		// `glowcap_managed_frame_release` runs on the next line, and `owned_from_view` copies it first; it handles a
		// null pointer or zero length.
		let out = unsafe { crate::owned_from_view(frame.bytes, frame.len) };
		// SAFETY: `frame` was filled by the successful `read_frame` call above and is released exactly once, after the
		// copy.
		unsafe { crate::sys::glowcap_managed_frame_release(&mut frame) };
		Ok(out)
	}

	/// Write one frame's bytes and flush.
	pub fn write_frame(&self, bytes: &[u8]) -> Result<()> {
		let f = crate::sys::GlowcapFrame {
			bytes: bytes.as_ptr(),
			len: bytes.len(),
			shape: crate::sys::FRAME_SHAPE_BYTE,
		};
		// SAFETY: `self.raw` is this `Connection`'s handle from `connect` or `accept`, released only by its `Drop`; its
		// `'a` borrow keeps the backend alive; `f` is a local `GlowcapFrame` whose `bytes` and `len` come from the
		// borrowed `bytes` slice, live for the call, and the callee reads it only during the call.
		check_tcp(unsafe {
			ffi::glowcap_tcp_conn_write_frame(self.raw, &f, core::ptr::null_mut(), 0, core::ptr::null_mut())
		})
	}
}

/// Interrupts a blocked frame read or write from another thread. It borrows
/// the connection, so the connection stays alive until every handle is gone.
/// `shutdown` returns the error the transport reports.
pub type ConnectionShutdown<'c> = crate::shutdown::ShutdownHandle<'c, ffi::GlowcapTcpConn>;

// SAFETY: the C shutdown entry is idempotent, permits concurrent operations,
// and leaves release to the owner.
unsafe impl crate::shutdown::Target for ffi::GlowcapTcpConn {
	type Output = Result<()>;

	unsafe fn shutdown(raw: *mut Self) -> Self::Output {
		// SAFETY: the caller holds the owner alive for this shutdown call.
		check_tcp(unsafe { ffi::glowcap_tcp_conn_shutdown(raw) })
	}
}

// SAFETY: a `Connection` owns a self-contained payload, its own TCP stream plus
// a copy of the netlayer's allocator, and shares no per-handle mutable state
// with the netlayer or sibling handles, so moving it to another thread and doing
// frame I/O on it touches only its own state. The allocator and the netlayer's
// `std.Io.Threaded` backend it shares are thread-safe under the concurrent
// blocking calls a borrowed handle makes off-thread (see `Listener` above).
unsafe impl Send for Connection<'_> {}

impl Drop for Connection<'_> {
	fn drop(&mut self) {
		// SAFETY: `self.raw` is this `Connection`'s handle from `connect` or `accept`, released only by its `Drop`; its
		// `'a` borrow keeps the backend alive, so the release runs once after every borrow of it ends.
		if let Err(error) = check_tcp(crate::sys::release_result_code(unsafe {
			ffi::glowcap_tcp_conn_release(self.raw, core::ptr::null_mut(), 0, core::ptr::null_mut())
		})) {
			crate::record_runtime_failure(crate::FailureLayer::Transport, "tcp-connection-drop-release", error);
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::Codec;

	#[test]
	fn the_default_set_is_the_sealed_profile_alone() {
		assert_eq!(Config::default().profiles, Profiles::NOISE_TCP);
		assert_eq!(
			Profiles::TCP.with(Profiles::NOISE_TCP).with(Profiles::CLEAR_KEYED_TCP),
			Profiles::ALL
		);
		assert_eq!(Profiles::TCP.with(Profiles::TCP), Profiles::TCP);
	}

	// A thread parked in accept wakes with a refusal when another thread
	// shuts the listener down through its borrowed handle.
	#[test]
	fn a_shutdown_handle_wakes_a_parked_accept() {
		let netlayer = Netlayer::new(Config::default()).unwrap();
		let listener = netlayer.listen("127.0.0.1", 0).unwrap();
		let stop = listener.shutdown_handle();
		let refused = std::thread::scope(|scope| {
			scope.spawn(|| {
				std::thread::sleep(std::time::Duration::from_millis(50));
				stop.shutdown();
			});
			listener.accept(None, Codec::Syrup, 4096).is_err()
		});
		assert!(refused, "accept after shutdown refuses");
	}

	// A thread parked in a frame read wakes with a refusal when another thread
	// shuts the connection down through its handle.
	#[test]
	fn a_shutdown_handle_wakes_a_parked_read() {
		let netlayer = Netlayer::new(Config::default()).unwrap();
		let listener = netlayer.listen("127.0.0.1", 0).unwrap();
		let port = listener.port().unwrap();
		let client = netlayer.connect("127.0.0.1", port, None, Codec::Syrup, 4096).unwrap();
		let _server = listener.accept(None, Codec::Syrup, 4096).unwrap();
		let stop = client.shutdown_handle();
		let refused = std::thread::scope(|scope| {
			scope.spawn(|| {
				std::thread::sleep(std::time::Duration::from_millis(50));
				stop.shutdown().unwrap();
			});
			client.read_frame().is_err()
		});
		assert!(refused, "a read parked before shutdown refuses");
	}

	#[test]
	fn shuttles_a_frame_over_a_real_tcp_socket() {
		// The netlayer owns the I/O backend; the listener and connections borrow
		// it, so a scoped thread holds those borrows (the borrowed
		// `Listener` is not `'static` and cannot enter `thread::spawn`).
		let netlayer = Netlayer::new(Config::default()).unwrap();
		let listener = netlayer.listen("127.0.0.1", 0).unwrap();
		let port = listener.port().unwrap();

		let received = std::thread::scope(|scope| {
			let server = scope.spawn(move || {
				let conn = listener.accept(None, Codec::Syrup, 4096).unwrap();
				conn.read_frame().unwrap()
			});

			let client = netlayer.connect("127.0.0.1", port, None, Codec::Syrup, 4096).unwrap();
			client.write_frame(b"<8'op:abort3\"bye>").unwrap();

			server.join().unwrap()
		});
		assert_eq!(received, b"<8'op:abort3\"bye>");
	}

	// A whole-frame round-trip over the blocking TCP transport: the server
	// reads the client's frame, answers with its own, and the client reads it
	// back, proving the `tcp` archive delimits and shuttles whole frames in
	// both directions. The frames are canned protocol bytes; the transport
	// archive owns framing, never dispatch.
	#[test]
	fn shuttles_whole_frames_in_both_directions_over_tcp() {
		const QUESTION: &[u8] = b"<10'op:deliver<11'desc:export7+>[5:hello]11+<19'desc:import-promise99+>>";
		const ANSWER: &[u8] = b"<8'op:abort7\"replied>";

		let netlayer = Netlayer::new(Config::default()).unwrap();
		let listener = netlayer.listen("127.0.0.1", 0).unwrap();
		let port = listener.port().unwrap();

		let reply = std::thread::scope(|scope| {
			let server = scope.spawn(move || {
				let conn = listener.accept(None, Codec::Syrup, 4096).unwrap();
				let frame = conn.read_frame().unwrap();
				assert_eq!(frame, QUESTION);
				conn.write_frame(ANSWER).unwrap();
			});

			let client = netlayer.connect("127.0.0.1", port, None, Codec::Syrup, 4096).unwrap();
			client.write_frame(QUESTION).unwrap();
			let frame = client.read_frame().unwrap();
			server.join().unwrap();
			frame
		});
		assert_eq!(reply, ANSWER);
	}
}
