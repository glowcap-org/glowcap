//! Thin projection of the driver's versioned deterministic failure record.
//!
//! Provider registration, listener close, and the consuming loop-release
//! barrier cannot use a thread-local text slot as their machine contract:
//! release destroys the owner, and rollback may add a second exact cause. This
//! module owns the one Rust projection of that fixed C record, which
//! `driver_loop::handle` fills through the loop it owns. Policy remains FFI.

use crate::sys::driver::{GlowcapDriverEvent, GlowcapDriverFailure};
use crate::{Error, Result};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DriverEventFailure {
	pub primary_result: i32,
	pub primary_name: String,
	pub secondary_result: i32,
	pub secondary_count: u32,
	pub carrier: Option<crate::CarrierFailure>,
	pub secondary_name: String,
}

impl DriverEventFailure {
	pub(crate) fn into_error(self, detail: String) -> Error {
		let mut error = Error::with_detail(self.primary_result, detail).with_carrier_failure(self.carrier);
		if self.secondary_count != 0 {
			error = error.with_secondary(Error::with_detail(self.secondary_result, self.secondary_name));
			error.secondary_count = self.secondary_count;
		}
		error
	}
}

pub(crate) fn empty() -> GlowcapDriverFailure {
	GlowcapDriverFailure {
		abi_version: crate::sys::DRIVER_FAILURE_ABI_VERSION,
		struct_size: core::mem::size_of::<GlowcapDriverFailure>(),
		primary_result: crate::sys::OK,
		secondary_result: crate::sys::OK,
		secondary_count: 0,
		carrier_phase: crate::abi_constants_gen::CARRIER_PHASE_NONE,
		carrier_detail_flags: 0,
		carrier_verification_flags: 0,
		carrier_peer_alert: 0,
		carrier_engine_code: 0,
		primary_name: core::ptr::null(),
		primary_name_len: 0,
		secondary_name: core::ptr::null(),
		secondary_name_len: 0,
	}
}

// SAFETY: callers pass a name pair from the driver while its record is live.
// Copy the borrowed view before the next pop or release.
unsafe fn name(ptr: *const u8, len: usize, field: &str) -> Result<String> {
	if len == 0 {
		return Ok(String::new());
	}
	if len > isize::MAX as usize {
		return Err(Error::with_detail(
			crate::sys::ERR_INTERNAL,
			format!("driver returned oversized {field}"),
		));
	}
	if ptr.is_null() {
		return Err(Error::with_detail(
			crate::sys::ERR_INTERNAL,
			format!("driver returned null {field} with nonzero length"),
		));
	}
	// SAFETY: the caller supplies a live view and the bounds above permit a slice.
	let bytes = unsafe { core::slice::from_raw_parts(ptr, len) };
	let text = core::str::from_utf8(bytes)
		.map_err(|_| Error::with_detail(crate::sys::ERR_INTERNAL, format!("driver returned non-UTF-8 {field}")))?;
	Ok(text.to_owned())
}

pub(crate) fn event(raw: &GlowcapDriverEvent) -> Result<Option<DriverEventFailure>> {
	// The two records have different layouts. Project only the diagnostic fields.
	let record = GlowcapDriverFailure {
		primary_result: raw.primary_result,
		secondary_result: raw.secondary_result,
		secondary_count: raw.secondary_count,
		carrier_phase: raw.carrier_phase,
		carrier_detail_flags: raw.carrier_detail_flags,
		carrier_verification_flags: raw.carrier_verification_flags,
		carrier_peer_alert: raw.carrier_peer_alert,
		carrier_engine_code: raw.carrier_engine_code,
		primary_name: raw.primary_name,
		primary_name_len: raw.primary_name_len,
		secondary_name: raw.secondary_name,
		secondary_name_len: raw.secondary_name_len,
		..empty()
	};
	project(raw.primary_result, record, "driver event")
}

fn project(code: i32, raw: GlowcapDriverFailure, operation: &str) -> Result<Option<DriverEventFailure>> {
	let carrier = crate::carrier_failure::decode(
		raw.carrier_phase,
		raw.carrier_detail_flags,
		raw.carrier_verification_flags,
		raw.carrier_peer_alert,
		raw.carrier_engine_code,
	)?;
	if let Some(problem) = crate::sys::driver_failure_problem(
		code,
		raw.primary_result,
		raw.primary_name_len != 0,
		raw.secondary_result,
		raw.secondary_count,
		raw.secondary_name_len != 0,
		carrier.is_some(),
	) {
		return Err(Error::with_detail(
			crate::sys::ERR_INTERNAL,
			format!("{operation} {problem}"),
		));
	}
	if code == crate::sys::OK {
		return Ok(None);
	}
	Ok(Some(DriverEventFailure {
		primary_result: raw.primary_result,
		secondary_result: raw.secondary_result,
		secondary_count: raw.secondary_count,
		carrier,
		// SAFETY: both name pairs are borrowed only during projection.
		primary_name: unsafe { name(raw.primary_name, raw.primary_name_len, "primary failure name")? },
		// SAFETY: as above for the first consequence.
		secondary_name: unsafe { name(raw.secondary_name, raw.secondary_name_len, "secondary failure name")? },
	}))
}

pub(crate) fn decode(code: i32, raw: GlowcapDriverFailure, operation: &str) -> Result<()> {
	match project(code, raw, operation)? {
		None => Ok(()),
		Some(failure) => {
			let detail = format!("{operation}: {}", failure.primary_name);
			Err(failure.into_error(detail))
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn malformed_records_are_rejected_before_reading_names() {
		let mut raw = empty();
		raw.primary_name_len = 1;
		let error = decode(crate::sys::OK, raw, "install").unwrap_err();
		assert_eq!(error.message(), Some("install returned success with failure data"));

		let mut raw = empty();
		raw.primary_result = crate::sys::ERR_IO;
		raw.primary_name_len = 1;
		raw.secondary_count = 2;
		let error = decode(crate::sys::ERR_IO, raw, "release").unwrap_err();
		assert_eq!(
			error.message(),
			Some("release returned an inconsistent secondary failure")
		);

		let mut raw = empty();
		raw.primary_result = crate::sys::ERR_IO;
		raw.primary_name_len = 1;
		let error = decode(crate::sys::ERR_IO, raw, "release").unwrap_err();
		assert_eq!(error.code(), crate::sys::ERR_INTERNAL);
		assert!(error.message().unwrap().contains("null primary"));
	}

	#[test]
	fn exact_primary_and_counted_secondary_survive_projection() {
		let primary = b"ProviderConfigurationConflict";
		let secondary = b"PackageReleaseFailed";
		let mut raw = empty();
		raw.primary_result = crate::sys::ERR_INVALID_ARGUMENT;
		raw.primary_name = primary.as_ptr();
		raw.primary_name_len = primary.len();
		raw.secondary_result = crate::sys::ERR_IO;
		raw.secondary_count = 3;
		raw.secondary_name = secondary.as_ptr();
		raw.secondary_name_len = secondary.len();
		raw.carrier_phase = crate::abi_constants_gen::CARRIER_PHASE_SECURE_HANDSHAKE;
		raw.carrier_detail_flags =
			crate::abi_constants_gen::CARRIER_DETAIL_PEER_ALERT | crate::abi_constants_gen::CARRIER_DETAIL_ENGINE_CODE;
		raw.carrier_verification_flags = 0x21;
		raw.carrier_peer_alert = 42;
		raw.carrier_engine_code = -0x2700;
		let error = decode(raw.primary_result, raw, "install").unwrap_err();
		assert_eq!(error.code(), crate::sys::ERR_INVALID_ARGUMENT);
		assert_eq!(error.message(), Some("install: ProviderConfigurationConflict"));
		assert_eq!(error.secondary_error_count(), 3);
		assert_eq!(error.secondary_errors()[0].message(), Some("PackageReleaseFailed"));
		assert_eq!(
			error.carrier_failure().unwrap().phase,
			crate::CarrierPhase::SecureHandshake
		);
		assert_eq!(error.carrier_failure().unwrap().peer_alert, Some(42));
		assert_eq!(error.carrier_failure().unwrap().engine_code, Some(-0x2700));
	}
}
