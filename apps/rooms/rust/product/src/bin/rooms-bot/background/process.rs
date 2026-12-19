//! The process of a background command: a shell in a process group of its
//! own, writing to a pseudoterminal the bot reads.
//!
//! The command sees a terminal on its input, output, and error output, so it
//! prints as it would for a person: unbuffered, in color, a line at a time.
//! What a reader types reaches the command's input as a person's typing
//! would, echoed and edited a line at a time. The terminal is not the
//! command's controlling terminal, so the command is ended by a signal to
//! its group and never by a key.
use crate::bot::{background::End, error::Error, group::Group};
use nix::{
	errno::Errno,
	fcntl::{FcntlArg, FdFlag, OFlag, fcntl},
	pty::{Winsize, openpty},
};
use rooms_application::live::terminal::Size;
use std::{
	io,
	os::{fd::OwnedFd, unix::process::CommandExt},
	path::Path,
	process::Stdio,
};
use tokio::{
	net::unix::pipe::{Receiver, Sender},
	process::Child,
	signal::unix::Signal,
};

/// The shell a background command runs in.
pub const SHELL: &str = "sh";
/// What the command is told its terminal understands.
const TERM: &str = "xterm-256color";

/// Where a command's output is read from: the bot's end of the
/// pseudoterminal, which is read as a pipe is.
pub struct Output(Receiver);

/// Where what a reader types is written: the bot's end of the
/// pseudoterminal again, which is written as a pipe is.
pub struct Input(Sender);

/// A pseudoterminal that has no command yet.
pub struct Terminal {
	output: Output,
	input: Input,
	/// The end the command holds.
	command: OwnedFd,
}

impl Terminal {
	/// Open a pseudoterminal of `size`. Neither end outlives an exec, so
	/// the command holds its end only as its input and outputs.
	pub fn open(size: Size) -> io::Result<Self> {
		let size = Winsize {
			ws_row: size.rows,
			ws_col: size.columns,
			ws_xpixel: 0,
			ws_ypixel: 0,
		};
		let ends = openpty(Some(&size), None)?;
		for end in [&ends.master, &ends.slave] {
			fcntl(end, FcntlArg::F_SETFD(FdFlag::FD_CLOEXEC))?;
		}
		let flags = OFlag::from_bits_retain(fcntl(&ends.master, FcntlArg::F_GETFL)?);
		fcntl(&ends.master, FcntlArg::F_SETFL(flags | OFlag::O_NONBLOCK))?;
		// The copy shares the end's flags, so it writes without blocking too.
		let written = ends.master.try_clone()?;
		Ok(Self {
			input: Input(Sender::from_owned_fd_unchecked(written)?),
			output: Output(Receiver::from_owned_fd_unchecked(ends.master)?),
			command: ends.slave,
		})
	}

	/// Start `command` in the shell, in `directory`, in a group of its own
	/// recorded as `record` under `groups`. A group that cannot be recorded
	/// is ended at once.
	pub fn start(
		self,
		command: &str,
		directory: &Path,
		groups: &Path,
		record: &str,
	) -> Result<(Process, Output, Input), Error> {
		let Self {
			output,
			input: typed,
			command: end,
		} = self;
		let shared = || Error::io("sharing a background command's terminal");
		let (input, error) = (end.try_clone().map_err(shared())?, end.try_clone().map_err(shared())?);
		let mut shell = tokio::process::Command::new(SHELL);
		shell
			.arg("-c")
			.arg(command)
			.env("TERM", TERM)
			.current_dir(directory)
			.stdin(Stdio::from(input))
			.stdout(Stdio::from(end))
			.stderr(Stdio::from(error));
		shell.as_std_mut().process_group(0);
		let exits =
			crate::bot::group::child_signals().map_err(Error::io("subscribing to a background command's exit"))?;
		let child = shell.spawn().map_err(Error::io("starting a background command"))?;
		let Some(leader) = child.id() else {
			return Err(Error::Usage(
				"the background command exited before it could be watched".into(),
			));
		};
		let group = match Group::record(groups, record, leader) {
			Ok(group) => group,
			Err(error) => {
				// best-effort: the leader is not reaped yet, so its number
				// still names the group, and every process the command
				// forked meanwhile ends with it. A group that refuses the
				// signal outlives the bot's record of it, and the start
				// reports the failure that left it unrecorded.
				let _ = crate::bot::group::end_unrecorded(leader);
				return Err(error);
			}
		};
		Ok((Process { group, child, exits }, output, typed))
	}
}

impl Output {
	/// The next bytes the command wrote, as many as are ready and fit, or
	/// none once every process that held the command's end has gone.
	pub async fn read(&self, into: &mut [u8]) -> io::Result<usize> {
		let mut filled = 0;
		loop {
			self.0.readable().await?;
			loop {
				match self.0.try_read(&mut into[filled..]) {
					Ok(0) => return Ok(filled),
					Ok(count) => {
						filled += count;
						if filled == into.len() {
							return Ok(filled);
						}
					}
					Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
					Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
					// Linux answers a read after the last close with this.
					Err(error) if error.raw_os_error() == Some(Errno::EIO as i32) => return Ok(filled),
					Err(error) => return Err(error),
				}
			}
			if filled > 0 {
				return Ok(filled);
			}
		}
	}
}

impl Input {
	/// Write what of `bytes` the terminal takes, once it takes any. A command
	/// that reads nothing fills the terminal's buffer, and this then waits
	/// until it reads.
	pub async fn write(&self, bytes: &[u8]) -> io::Result<usize> {
		loop {
			self.0.writable().await?;
			match self.0.try_write(bytes) {
				Err(error) if matches!(error.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted) => {}
				written => return written,
			}
		}
	}
}

/// A running command and its group. Dropping it ends the group, so a bot
/// that stops serving leaves no command behind.
pub struct Process {
	// The group must be signalled before dropping the child can reap it.
	group: Group,
	child: Child,
	exits: Signal,
}

impl Process {
	/// Wait until the command's shell has exited, without reaping it.
	pub async fn exited(&mut self) -> io::Result<()> {
		self.group.exited(&mut self.exits).await
	}

	/// End every process still in the group, reap the shell, and say how
	/// the command ended. `stopped` says it was asked to end.
	pub async fn finish(mut self, stopped: bool) -> End {
		use std::os::unix::process::ExitStatusExt;
		if self.group.stop(&mut self.child, &mut self.exits).await.is_err() {
			return End::Lost;
		}
		let status = self.child.wait().await;
		// best-effort: a record left behind names a group with no members,
		// which the next start finds gone and forgets.
		let _ = self.group.end();
		match status {
			Ok(_) if stopped => End::Stopped,
			Ok(status) => End::Exited(
				status
					.code()
					.or_else(|| status.signal().map(|signal| 128 + signal))
					.unwrap_or(-1),
			),
			Err(_) => End::Lost,
		}
	}
}

impl Drop for Process {
	fn drop(&mut self) {
		self.group.abandon(&mut self.child);
	}
}
