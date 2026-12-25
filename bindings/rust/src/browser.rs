//! Browser I/O for the shared Rust Host. These adapters move opaque bytes.
//! The Host still owns framing, identity admission, and CapTP execution.
//!
//! Passing a socket transfers exclusive use of its event-handler properties.
//! Keep the resulting Channel in Session custody, or await Channel::close for
//! an unused channel. Dropping an unused channel requests closure and detaches
//! callbacks but cannot report whether the browser completed physical closure.
mod events;
mod io;
pub mod relay;
mod rtc_peer;
mod socket;
mod state;
pub use rtc_peer::{RtcPeer, RtcRole};

use crate::{Channel, abi_constants::*};
use socket::Socket;
use state::{Failure, State};
use std::{cell::RefCell, io as std_io, rc::Rc};
use web_sys::{RtcDataChannel, WebSocket};

/// Open a WebSocket and immediately transfer it to a Channel. The Session's
/// handshake budget includes the opening connection. No detached open task or
/// second pre-open callback owner exists.
pub fn open_websocket(url: &str) -> std_io::Result<Channel> {
	WebSocket::new(url).map(websocket).map_err(socket::js_error)
}

/// Adopt an opening or open WebSocket carrying a byte-transparent stream.
pub fn websocket(socket: WebSocket) -> Channel {
	let shared = Shared::new(Socket::WebSocket(socket));
	let close = io::Closer::new(shared.clone());
	Channel::byte_chunks(io::Reader(shared.clone()), io::StreamWriter::new(shared), close)
}

/// Adopt an opening or open ordered, reliable RTCDataChannel. Invalid channel
/// configuration is retained as an I/O failure and retired through the same
/// observed close path. Signaling must authenticate the association between
/// remote SDP and a peer key before supplying Session identity proof. The
/// browser's DTLS implementation checks the SDP fingerprint. The caller still
/// owns the peer connection. Use RtcPeer to transfer both resources together.
pub fn data_channel(channel: RtcDataChannel) -> Channel {
	data_channel_status(channel).0
}

fn data_channel_status(channel: RtcDataChannel) -> (Channel, Rc<Shared>) {
	let shared = Shared::new(Socket::DataChannel(channel));
	let close = io::Closer::new(shared.clone());
	if let Socket::DataChannel(dc) = &shared.socket
		&& (!socket::ordered(dc) || dc.max_retransmits().is_some() || dc.max_packet_life_time().is_some())
	{
		shared.fail(
			std_io::ErrorKind::InvalidInput,
			"RTCDataChannel must be ordered and reliable",
		);
	}
	(
		Channel::packets(io::Reader(shared.clone()), io::MessageWriter(shared.clone()), close),
		shared,
	)
}

struct Shared {
	socket: Socket,
	state: RefCell<State>,
}

impl Shared {
	fn new(socket: Socket) -> Rc<Self> {
		socket.configure();
		Rc::new(Self {
			socket,
			state: RefCell::new(State::default()),
		})
	}
	/// End the channel with a failure. Its reader takes what arrived before the
	/// failure, and then the failure.
	fn fail(&self, kind: std_io::ErrorKind, message: impl Into<String>) {
		let ends = self.state.borrow_mut().fail(Failure(kind, message.into()));
		if ends {
			self.close_socket();
		}
	}
	/// Close the channel from this side, which abandons what nobody has read.
	fn request_close(&self) {
		let ends = self.state.borrow_mut().close();
		if ends {
			self.close_socket();
		}
	}
	fn close_socket(&self) {
		if let Err(error) = self.socket.close() {
			// A refusal is terminal for this barrier. Its error explicitly denies
			// successful physical retirement; the closer detaches all callbacks.
			self.retirement_failed(error.kind(), error.to_string());
		}
	}
	/// Physical retirement itself failed: the socket refused to close, or its
	/// close outlived the deadline. The channel is closed either way, the
	/// failure stands as its first if it has none, and only this answers the
	/// closer.
	fn retirement_failed(&self, kind: std_io::ErrorKind, message: impl Into<String>) {
		self.state.borrow_mut().unretired(Failure(kind, message.into()));
	}
	fn inbound_limit(&self) -> usize {
		match self.socket {
			Socket::WebSocket(_) => BINDING_WEBSOCKET_INBOUND_HIGH_WATER_BYTES,
			Socket::DataChannel(_) => WEBRTC_DATA_CHANNEL_QUEUE_BYTES,
		}
	}
}
