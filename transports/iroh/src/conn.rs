//! The blocking per-connection surface: remote identity, read, write,
//! flush, and the close/free release pair every ownership mode funnels into.

use super::*;

/// Write the connection's QUIC-authenticated remote endpoint id, the 32-byte
/// Ed25519 public key TLS verified during the handshake, into `out_key32`.
/// This is the transport-layer peer proof the driver installs as pre-feed
/// CapTP hello policy on accept paths (ADR-0028). A dial already carries the
/// same guarantee, since iroh refuses to connect to any endpoint but the id
/// it was asked for. Returns 0 on success, -1 on failure. Borrows the handle.
///
/// # Safety
/// `conn` must be null or a live connection handle. `out_key32` must be null
/// or address 32 writable bytes. Null pointers are refused.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_conn_remote_node_id(
	conn: *const GlowcapIrohConn,
	out_key32: *mut u8,
) -> i32 {
	let copy = |conn: &GlowcapIrohConn| {
		// SAFETY: the contract makes `out_key32` null or 32 writable bytes, and a null pointer answers `None`.
		let Some(out) = (unsafe { caller_out(out_key32, 32) }) else {
			return -1;
		};
		out.write_copy_of_slice(conn.conn.remote_id().as_bytes());
		0
	};
	// SAFETY: the handle contract `borrowed` states.
	unsafe { borrowed(conn, -1, copy) }
}

/// Read up to `len` bytes from the stream into `buf`, blocking until at least
/// one byte arrives. Returns the byte count (> 0), 0 at clean end of stream
/// (the partner finished its send side or closed the connection cleanly), or
/// -1 on error. Borrows the handle.
///
/// # Safety
/// `conn` must be null or a live connection handle. For nonzero `len`, `buf` must
/// address `len` writable bytes that nothing else accesses during the call. Null
/// pointers and unrepresentable lengths are refused defensively. A zero-length
/// read does not dereference `buf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_conn_read(conn: *mut GlowcapIrohConn, buf: *mut u8, len: usize) -> isize {
	let read = |conn: &GlowcapIrohConn| {
		if len == 0 {
			return 0;
		}
		// SAFETY: the `# Safety` contract has the caller keep `len` writable bytes at `buf` that nothing else accesses
		// during the call; the slots are dropped when this closure returns.
		let Some(dest) = (unsafe { caller_out(buf, len) }) else {
			return -1;
		};
		let mut guard = match conn.recv.lock() {
			Ok(guard) => guard,
			Err(_) => return -1,
		};
		// The stream was moved into the reader task by `conn_set_nonblocking`;
		// the blocking read is no longer this caller's to make.
		let recv = match guard.as_mut() {
			Some(recv) => recv,
			None => return -1,
		};
		use iroh::endpoint::ReadError;
		use tokio::io::{AsyncRead, ReadBuf};
		// `RecvStream::read` takes initialized bytes, so read through its `AsyncRead` impl into the uninitialized slots.
		// Both share one poll, and `AsyncRead` reports a `ReadError` as the source of its `io::Error`.
		let mut dest = ReadBuf::uninit(dest);
		let read = std::future::poll_fn(|cx| std::pin::Pin::new(&mut *recv).poll_read(cx, &mut dest));
		match conn.rt.block_on(read).map_err(std::io::Error::downcast::<ReadError>) {
			// A finished stream fills nothing, which reads as end-of-stream.
			Ok(()) => isize::try_from(dest.filled().len()).unwrap_or(-1),
			// A clean connection-level close is end-of-stream, not a fault.
			Err(Ok(ReadError::ConnectionLost(
				ConnectionError::ApplicationClosed(_) | ConnectionError::LocallyClosed,
			))) => 0,
			Err(_) => -1,
		}
	};
	// SAFETY: the handle contract `borrowed` states.
	unsafe { borrowed(conn, -1, read) }
}

/// Write all `len` bytes from `buf` to the stream, blocking until accepted by
/// the QUIC flow-control window. Returns `len`, or -1 on error. Borrows the
/// handle.
///
/// # Safety
/// `conn` must be null or a live connection handle. For nonzero `len`, `buf` must
/// address `len` readable bytes that nothing modifies during the call. Null
/// pointers and unrepresentable lengths are refused defensively. A zero-length
/// write does not dereference `buf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_conn_write(
	conn: *mut GlowcapIrohConn,
	buf: *const u8,
	len: usize,
) -> isize {
	let write = |conn: &GlowcapIrohConn| {
		if len == 0 {
			return 0;
		}
		// SAFETY: the `# Safety` contract has the caller keep `len` readable bytes at `buf` that nothing modifies during
		// the call; `write_all` finishes reading the slice before this closure returns.
		let Some(src) = (unsafe { caller_slice(buf, len) }) else {
			return -1;
		};
		let mut guard = match conn.send.lock() {
			Ok(guard) => guard,
			Err(_) => return -1,
		};
		let send = match guard.as_mut() {
			Some(send) => send,
			None => return -1,
		};
		match conn.rt.block_on(send.write_all(src)) {
			Ok(()) => {
				conn.written.store(true, Ordering::Relaxed);
				// `caller_slice` bounded the length by `isize::MAX` bytes.
				src.len() as isize
			}
			Err(_) => -1,
		}
	};
	// SAFETY: the handle contract `borrowed` states.
	unsafe { borrowed(conn, -1, write) }
}

/// Report stream health after writes. QUIC transmits written bytes eagerly, so
/// there is no buffered data to push. This returns 0 while the connection is
/// alive and -1 once it is closed or lost. Borrows the handle.
///
/// # Safety
/// `conn` must be null or a live connection handle. Null is refused.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_conn_flush(conn: *mut GlowcapIrohConn) -> i32 {
	// SAFETY: the handle contract `borrowed` states.
	unsafe { borrowed(conn, -1, |conn| if conn.conn.close_reason().is_some() { -1 } else { 0 }) }
}

/// The partner did not acknowledge every byte of a finished stream.
#[derive(Debug)]
pub(crate) struct Unacknowledged;

/// End a send stream so that its partner keeps the last bytes: finish it, then
/// wait until `deadline` for the partner to acknowledge every byte. Closing the
/// QUIC connection earlier would discard whatever is still in flight. Fails when
/// the deadline passes, the partner stops the stream, or the connection is lost
/// first. A partner that closed the connection reads no more, so nothing is owed
/// to it and its close is a success. Both surfaces release through here.
pub(crate) async fn farewell(mut send: SendStream, deadline: tokio::time::Instant) -> Result<(), Unacknowledged> {
	send.finish().map_err(|_| Unacknowledged)?;
	match tokio::time::timeout_at(deadline, send.stopped()).await {
		Ok(Ok(None) | Err(StoppedError::ConnectionLost(ConnectionError::ApplicationClosed(_)))) => Ok(()),
		Ok(Ok(Some(_)) | Err(_)) | Err(_) => Err(Unacknowledged),
	}
}

/// Run the farewell of a blocking connection and wait for it. The runtime polls
/// it and this thread waits on a channel, because `Handle::block_on` panics when
/// the caller is itself inside a Tokio runtime.
fn farewell_blocking(rt: &tokio::runtime::Handle, send: SendStream) -> Result<(), Unacknowledged> {
	let (done, outcome) = std::sync::mpsc::sync_channel(1);
	rt.spawn(async move {
		let deadline = tokio::time::Instant::now() + CLOSE_DRAIN_TIMEOUT;
		// best-effort: the receiver outlives this send, since the caller waits for it.
		let _ = done.send(farewell(send, deadline).await);
	});
	outcome.recv().unwrap_or(Err(Unacknowledged))
}

/// Close the connection gracefully. The readiness surface hands its last bytes to
/// the writer task and returns. The blocking surface waits for the partner to
/// acknowledge what it wrote, then closes QUIC, and the partner reads every byte
/// before its end of stream. Fails when accepted bytes may be lost.
/// `glowcap_iroh_sidecar_conn_free` runs this first, so it is not exported: no C
/// caller needs the close without the free.
fn conn_close(conn: &GlowcapIrohConn) -> Result<(), Unacknowledged> {
	catch_unwind(AssertUnwindSafe(|| {
		// On the readiness surface, ownership has already transferred to the
		// tasks. Let the writer drain every admitted byte and finish its stream;
		// closing the QUIC connection here would discard the final owned batch.
		if let Some(nb) = conn.nb.get() {
			let mut out = nb.outbound.lock().unwrap_or_else(|poisoned| {
				conn.writers.record_failure();
				poisoned.into_inner()
			});
			out.closed = true;
			drop(out);
			nb.close_work.notify_one();
			nb.write_work.notify_one();
			return Ok(());
		}
		// Take the stream only when no writer is mid-call. Waiting for the lock
		// would deadlock with a writer parked on QUIC flow control, which the
		// close below unblocks and which then answers -1 to its own caller.
		let send = conn.send.try_lock().ok().and_then(|mut send| send.take());
		let delivered = match send {
			_ if !conn.written.load(Ordering::Relaxed) => Ok(()),
			Some(send) => farewell_blocking(&conn.rt, send),
			None => Err(Unacknowledged),
		};
		// A thread may be parked in a blocking call. Closing the connection wakes
		// it without waiting on its stream lock.
		conn.conn.close(0u32.into(), b"");
		delivered
	}))
	.unwrap_or_else(|_| {
		conn.writers.record_failure();
		Err(Unacknowledged)
	})
}

/// Release a connection handle. Closes the connection if still open. Every
/// connection must be freed before its endpoint. Returns 0, or -1 when accepted
/// bytes may not have reached the partner or the teardown failed. The handle is
/// freed on every outcome.
///
/// A blocking connection that wrote bytes waits here until the partner has
/// acknowledged all of them, for `CLOSE_DRAIN_TIMEOUT` at most. One that wrote
/// nothing, or whose write is still parked on another thread, closes without
/// waiting. The answer is -1 when the wait ends without the acknowledgement, and
/// when a parked write kept release from waiting for the bytes written before it.
/// A partner that closed the connection first reads no more, which is a success.
/// A readiness connection never waits here. Its writer task does this instead, and
/// nothing reports what that task could not deliver.
///
/// Safe to call while another thread is parked in a blocking `conn_read` or
/// `conn_write` on the same handle (the teardown a binding hits when it releases
/// a connection whose inbound loop is still parked on a read): closing the QUIC
/// connection makes the parked call return, and acquiring both stream
/// locks before the drop fences against it, once the locks are free, no
/// blocking call is still borrowing this box, so the free below cannot race one.
///
/// # Safety
/// `conn` must be null or an owned connection handle not already freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_conn_free(conn: *mut GlowcapIrohConn) -> i32 {
	// SAFETY: this function's `# Safety` contract makes `conn` null or an owned connection handle from `make_conn`
	// that has not been freed, and `as_ref` maps null to `None`. `conn_ref` is last used before `reclaimed`
	// takes the allocation back.
	let Some(conn_ref) = (unsafe { conn.as_ref() }) else {
		return 0;
	};
	// Deliver the last bytes, then close, which unblocks any parked blocking read
	// or write. It never waits for a stream lock, so a writer parked on flow
	// control cannot deadlock it.
	let closed = conn_close(conn_ref);
	if conn_ref.nb.get().is_none() {
		let _ = catch_unwind(AssertUnwindSafe(|| {
			// Fence: wait out an in-flight blocking call. A reader/writer holds
			// `recv`/`send` for the whole `block_on`; once close has unblocked it,
			// acquiring both locks proves the call has returned its borrow. The
			// guards drop at the end of this block, before the box is freed.
			let _recv = conn_ref.recv.lock();
			let _send = conn_ref.send.lock();
		}));
	}
	// An owned clone, so recording a failure after the box is freed touches no
	// freed memory.
	let writers = conn_ref.writers.clone();
	// SAFETY: the lock fence ended all borrows, and this call owns the allocation.
	let reclaimed = unsafe {
		reclaimed(conn, |inner| {
			let inner = *inner;
			// The reader has no useful work after local release; abort it. The writer
			// owns every byte `conn_try_write` admitted, so detach it. Its writer permit
			// remains the endpoint's explicit barrier before runtime shutdown, without
			// retaining one completed JoinHandle per lifetime connection.
			if let Some((reader, writer)) = inner.nb_tasks.into_inner() {
				reader.abort();
				drop(writer);
			}
			Ok::<(), core::convert::Infallible>(())
		})
	};
	if reclaimed != 0 {
		writers.record_failure();
	}
	if closed.is_err() { -1 } else { reclaimed }
}

#[cfg(test)]
mod contract_tests {
	use super::*;

	#[test]
	fn null_blocking_handles_are_refused_without_dereference() {
		// SAFETY: the test passes only null pointers with nonzero lengths, and each function under test checks `conn`
		// for null and returns -1 before it dereferences `conn` or touches `buf` or `out_key32`.
		unsafe {
			assert_eq!(
				glowcap_iroh_sidecar_conn_remote_node_id(std::ptr::null(), std::ptr::null_mut()),
				-1
			);
			assert_eq!(
				glowcap_iroh_sidecar_conn_read(std::ptr::null_mut(), std::ptr::null_mut(), 1),
				-1
			);
			assert_eq!(
				glowcap_iroh_sidecar_conn_write(std::ptr::null_mut(), std::ptr::null(), 1),
				-1
			);
			assert_eq!(glowcap_iroh_sidecar_conn_flush(std::ptr::null_mut()), -1);
		}
	}
}
