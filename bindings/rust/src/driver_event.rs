//! Owned, validated projection of the driver's borrowed event record.

pub use crate::driver_failure::DriverEventFailure;
use crate::host_action_gen::{self, HostAction};
use crate::sys::{self, driver::GlowcapDriverEvent, host as ffi_host};
use crate::{Error, Result};

pub enum LoopEvent {
	Opened {
		operation_id: u64,
		session: *mut ffi_host::GlowcapHostSession,
	},
	OpenFailed {
		operation_id: u64,
		failure: DriverEventFailure,
	},
	ListenerReady {
		listener: u64,
	},
	ListenerFailed {
		listener: u64,
		failure: DriverEventFailure,
	},
	Accepted {
		listener: u64,
		session: *mut ffi_host::GlowcapHostSession,
	},
	SessionClosed {
		session: *mut ffi_host::GlowcapHostSession,
		failure: Option<DriverEventFailure>,
	},
	Completion(HostAction),
}

pub(crate) fn decode(event: &GlowcapDriverEvent) -> Result<LoopEvent> {
	match event.kind {
		sys::DRIVER_EVENT_OPENED => Ok(LoopEvent::Opened {
			operation_id: event.operation_id,
			session: event.session,
		}),
		sys::DRIVER_EVENT_OPEN_FAILED => Ok(LoopEvent::OpenFailed {
			operation_id: event.operation_id,
			failure: decode_failure(event)?,
		}),
		sys::DRIVER_EVENT_LISTENER_READY => Ok(LoopEvent::ListenerReady {
			listener: event.listener_id,
		}),
		sys::DRIVER_EVENT_LISTENER_FAILED => Ok(LoopEvent::ListenerFailed {
			listener: event.listener_id,
			failure: decode_failure(event)?,
		}),
		sys::DRIVER_EVENT_ACCEPTED => Ok(LoopEvent::Accepted {
			listener: event.listener_id,
			session: event.session,
		}),
		sys::DRIVER_EVENT_SESSION_CLOSED => Ok(LoopEvent::SessionClosed {
			session: event.session,
			failure: crate::driver_failure::event(event)?,
		}),
		sys::DRIVER_EVENT_COMPLETION => Ok(LoopEvent::Completion(host_action_gen::decode(&event.action)?)),
		_ => Err(Error::with_detail(
			sys::ERR_INTERNAL,
			format!("driver returned unknown event kind {}", event.kind),
		)),
	}
}

fn decode_failure(event: &GlowcapDriverEvent) -> Result<DriverEventFailure> {
	crate::driver_failure::event(event)?.ok_or_else(|| {
		Error::with_detail(
			sys::ERR_INTERNAL,
			"driver returned a failure event without a failure".into(),
		)
	})
}

pub(crate) fn failure_error(failure: DriverEventFailure, operation: &str) -> Error {
	let detail = if failure.primary_name.is_empty() {
		format!("{operation} failed")
	} else {
		format!("{operation} failed: {}", failure.primary_name)
	};
	failure.into_error(detail)
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn event_failure_checks_lengths_and_count_before_copying() {
		// SAFETY: a zeroed C event contains only integer fields and null pointers.
		let mut event: GlowcapDriverEvent = unsafe { core::mem::zeroed() };
		event.kind = sys::DRIVER_EVENT_OPEN_FAILED;
		assert!(decode(&event).is_err());
		event.primary_result = sys::ERR_IO;
		event.primary_name = b"x".as_ptr();
		event.primary_name_len = usize::MAX;
		assert!(decode(&event).is_err());
		event.primary_name_len = 1;
		event.secondary_count = 1;
		assert!(decode(&event).is_err());
	}
}
