//! The build script's release transfer, bounded in size and in how long the
//! server may stay silent, and isolated from user curl configuration.
//! Transport policy is selected by the caller.
use std::io;
use std::path::Path;
use std::process::Command;

pub fn download(
	url: &str,
	destination: &Path,
	user_agent: &str,
	max_bytes: u64,
	stall_seconds: u64,
	transport_args: &[&str],
) -> io::Result<bool> {
	// -q must be the first argument to suppress the default curl config.
	Command::new("curl")
		.args(["-q", "-gfsSL"])
		.args(transport_args)
		.arg("--connect-timeout")
		.arg(stall_seconds.to_string())
		.args(["--speed-limit", "1", "--speed-time"])
		.arg(stall_seconds.to_string())
		.arg("--max-filesize")
		.arg(max_bytes.to_string())
		.args(["-A", user_agent, "-o"])
		.arg(destination)
		.args(["--", url])
		.status()
		.map(|status| status.success())
}
