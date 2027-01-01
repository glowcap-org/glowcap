//! Shared IPv4 TCP socket helpers for the platform completion backends.
//!
//! `kqueue` (Darwin), `uring` (Linux), and `epoll` (Linux) open IPv4 listeners with
//! `SO_REUSEADDR`, mint outbound stream sockets, and pack an `IpAddress` into a
//! connect sockaddr. Those policies live here once. Platform differences stay
//! explicit via comptime OS: Darwin marks fds nonblocking for readiness (and
//! carries the BSD `sockaddr_in` len byte). Linux leaves fds blocking by
//! default because io_uring's accept/connect are completion-based. epoll marks
//! its sockets nonblocking after these shared constructors return.

const std = @import("std");
const builtin = @import("builtin");
const completion = @import("loop.zig");
const contract = @import("contract.zig");

const linux = std.os.linux;

/// Which platform socket ABI the helpers drive. Call sites pass a comptime
/// value matching the backend (`kqueue` as `.darwin`, `uring` as `.linux`).
pub const Os = enum {
    darwin,
    linux,
};

/// End writes only on a TCP socket, preserving its receive side.
pub fn finishSocketWrites(fd: i32) bool {
    if (fd < 0) return false;
    return switch (builtin.target.os.tag) {
        .linux => linux.errno(linux.shutdown(fd, linux.SHUT.WR)) == .SUCCESS,
        .macos => std.c.shutdown(fd, std.c.SHUT.WR) == 0,
        else => false,
    };
}

/// TCP shutdown operations, shared by readiness and completion backends.
/// The backend still owns the descriptor and any outstanding operations.
pub fn Shutdown(comptime os: Os, comptime Backend: type) type {
    return struct {
        /// End writes after the last send, leaving the existing reader live.
        /// Synthetic adapter descriptors never name an OS socket.
        pub fn finishWrites(_: *Backend, fd: Backend.Fd) bool {
            return finishSocketWrites(fd);
        }

        /// Unblock an armed receive immediately before closing its socket.
        pub fn shutdownFd(_: *Backend, fd: Backend.Fd) void {
            // best-effort: close still retires an already disconnected socket.
            switch (os) {
                .linux => _ = linux.shutdown(fd, linux.SHUT.RDWR),
                .darwin => _ = std.c.shutdown(fd, std.c.SHUT.RDWR),
            }
        }
    };
}

/// IPv4 host + port extracted from a platform `ConnectTarget`.
pub const Ip4 = struct {
    bytes: [4]u8,
    port: u16,
};

pub fn ip4FromTarget(target: std.Io.net.IpAddress) error{AddressFamilyUnsupported}!Ip4 {
    return switch (target) {
        .ip4 => |ip4| .{ .bytes = ip4.bytes, .port = ip4.port },
        .ip6 => error.AddressFamilyUnsupported,
    };
}

/// Platform `sockaddr_in` for bind/connect. Darwin's leading `len` byte is
/// absent on Linux, keep both layouts named, never papered over.
pub fn SockaddrIn(comptime os: Os) type {
    return switch (os) {
        .darwin => extern struct {
            len: u8 = @sizeOf(@This()),
            family: u8 = af_inet,
            port: u16, // network byte order
            addr: u32, // network byte order
            zero: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
        },
        .linux => extern struct {
            family: linux.sa_family_t = linux.AF.INET,
            port: u16, // network byte order
            addr: u32, // network byte order
            zero: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
        },
    };
}

pub fn sockaddrIn4(comptime os: Os, ip4: Ip4) SockaddrIn(os) {
    return .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = std.mem.nativeToBig(u32, std.mem.readInt(u32, &ip4.bytes, .big)),
    };
}

pub fn loopbackIp4(port: u16) Ip4 {
    return .{ .bytes = .{ 127, 0, 0, 1 }, .port = port };
}

/// Open an outbound IPv4 TCP socket. Darwin sets `O_NONBLOCK` (kqueue readiness)
/// and `SO_NOSIGPIPE` (no process-global signal on a torn-down peer). Linux
/// stays blocking by default because io_uring owns async connect and send SQEs
/// do not raise SIGPIPE into the process. The epoll backend marks its socket
/// nonblocking after this shared constructor returns.
pub fn openSocket(comptime os: Os) !i32 {
    const fd = try openStream(os);
    errdefer closeFd(os, fd);
    if (os == .darwin) {
        if (!setNonblocking(fd)) return error.SocketFailed;
        if (!setNoSigpipe(fd)) return error.SocketFailed;
    }
    return fd;
}

/// Bind+listen on `ip4` with `SO_REUSEADDR` so a pinned-port restart can reclaim
/// a socket still in TIME_WAIT. Do not set `SO_REUSEPORT`: a
/// listener represents one identity-bearing OCapN Host, so concurrent address
/// sharing would let the kernel route dials to different peers. Darwin also
/// marks the listener nonblocking so stale readiness never parks the loop in
/// `accept(2)`. The epoll backend does the same after construction.
pub fn openListener(comptime os: Os, ip4: Ip4) !i32 {
    const fd = try openStream(os);
    errdefer closeFd(os, fd);
    if (os == .darwin) {
        if (!setNonblocking(fd)) return error.SocketFailed;
    }
    try setReuseAddr(os, fd);
    var addr = sockaddrIn4(os, ip4);
    try bind(os, fd, &addr);
    try listen(os, fd, completion.listen_backlog);
    return fd;
}

/// A bound, listening IPv4 fd plus the resolved local port (for `bind(0)`).
pub const BoundListener = struct { fd: i32, port: u16 };

/// Bind+listen on `ip4` with `SO_REUSEADDR` alone and blocking semantics, for
/// the blocking TCP tier. `SO_REUSEPORT` stays off for `openListener`'s
/// identity reason. `SO_REUSEADDR` here is a restart contract with two
/// generations: the kernel lets a bind reclaim a port whose previous owner
/// left sockets in TIME_WAIT only when the old and the new listener both set
/// the option, so every blocking listener sets it unconditionally. A
/// predecessor without it parks the port for the full TIME_WAIT minute, which
/// is how a stateful server restarted onto its pinned port fails
/// under load. The fd stays blocking on both platforms: the blocking listener
/// wants `accept(2)` to park its caller.
pub fn openListenerReuseAddr(comptime os: Os, ip4: Ip4, backlog: u31) !BoundListener {
    const fd = try openStream(os);
    errdefer closeFd(os, fd);
    try setReuseAddr(os, fd);
    var addr = sockaddrIn4(os, ip4);
    try bind(os, fd, &addr);
    try listen(os, fd, backlog);
    return .{ .fd = fd, .port = (try boundIp4(os, fd)).port };
}

/// The local IPv4 address of a bound socket, resolving a `bind(0)` port draw.
/// `addr` already occupies network-order bytes in memory. `@bitCast` preserves
/// those bytes on either host endian rather than interpreting the integer.
pub fn boundIp4(comptime os: Os, fd: i32) !Ip4 {
    var out: SockaddrIn(os) = undefined;
    switch (os) {
        .darwin => {
            const c = std.c;
            var len: c.socklen_t = @sizeOf(SockaddrIn(os));
            if (c.getsockname(fd, @ptrCast(&out), &len) < 0) return error.SocketFailed;
        },
        .linux => {
            var len: u32 = @sizeOf(SockaddrIn(os));
            try checkLinux(linux.getsockname(fd, @ptrCast(&out), &len), error.SocketFailed);
        },
    }
    return .{
        .bytes = @bitCast(out.addr),
        .port = std.mem.bigToNative(u16, out.port),
    };
}

/// Set `O_NONBLOCK` on an fd. Every fd the kqueue backend submits on must be
/// nonblocking: readiness can go stale, and a blocking `send`/`accept` would
/// park the whole loop. Accepted fds need this too (Darwin does not inherit
/// the flag across `accept(2)`). Linux epoll uses it after the shared socket
/// constructors. io_uring callers do not use it.
pub fn setNonblocking(fd: i32) bool {
    if (comptime builtin.target.os.tag == .linux) {
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.errno(flags) != .SUCCESS) return false;
        const nonblocking: u32 = @bitCast(linux.O{ .NONBLOCK = true });
        return linux.errno(linux.fcntl(fd, linux.F.SETFL, flags | nonblocking)) == .SUCCESS;
    }
    const c = std.c;
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return false;
    const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
    return c.fcntl(fd, c.F.SETFL, flags | nonblock) >= 0;
}

/// Whether `fd` is a socket in the listening state (`SO_ACCEPTCONN`). A
/// descriptor that is not a socket, or that cannot be asked, is not.
pub fn isListening(fd: i32) bool {
    var value: i32 = 0;
    if (comptime builtin.target.os.tag == .linux) {
        var len: u32 = @sizeOf(i32);
        const rc = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ACCEPTCONN, std.mem.asBytes(&value), &len);
        return linux.errno(rc) == .SUCCESS and value != 0;
    }
    const c = std.c;
    var len: c.socklen_t = @sizeOf(i32);
    return c.getsockopt(fd, c.SOL.SOCKET, c.SO.ACCEPTCONN, &value, &len) == 0 and value != 0;
}

/// One attempt on a nonblocking listener. An accepted descriptor whose
/// publication flags could not be installed has already been closed.
pub const ReadyAccept = union(enum) {
    stream: std.Io.net.Stream,
    would_block,
    arrival_failed: error{SocketConfigurationFailed},

    pub fn unwrap(self: ReadyAccept) error{ ConnectionLost, SocketConfigurationFailed }!std.Io.net.Stream {
        return switch (self) {
            .stream => |stream| stream,
            .would_block => error.ConnectionLost,
            .arrival_failed => |err| err,
        };
    }
};

/// The errnos with which `accept` reports one queued connection that failed
/// before it was taken: a reset (`ECONNABORTED`) and, on Linux, the new
/// socket's own pending network error, which `accept(2)` says to retry as
/// `EAGAIN`. The arrival is gone and the listener is not. `ENONET` exists only
/// on Linux.
const arrival_lost_errnos = .{ "CONNABORTED", "PROTO", "NOPROTOOPT", "OPNOTSUPP", "NETDOWN", "NETUNREACH", "HOSTDOWN", "HOSTUNREACH", "NONET" };

fn acceptArrivalLost(errno: std.posix.E) bool {
    inline for (arrival_lost_errnos) |name| {
        if (@hasField(std.posix.E, name) and errno == @field(std.posix.E, name)) return true;
    }
    return false;
}

/// A lost arrival and a queue drained since the readiness notification both
/// leave the listener waiting for the next connection.
fn acceptPending(errno: std.posix.E) bool {
    return errno == .AGAIN or acceptArrivalLost(errno);
}

/// The completion failure for an accept errno. A lost arrival is
/// `ConnectionAborted` whatever its errno, so every loop re-arms past it as it
/// does past a reset. Any other errno projects as it does for other operations.
pub fn acceptFailure(errno: std.posix.E) anyerror {
    return if (acceptArrivalLost(errno)) error.ConnectionAborted else contract.failureFromErrno(errno);
}

pub const testing = if (builtin.is_test) struct {
    pub const pendingOnAccept = acceptPending;
} else struct {};

/// Why the kernel refused an accept on a live listener: the descriptor
/// quotas, memory, or an errno no other row names. The listener stays open,
/// and its owner decides whether to retry.
pub const AcceptRefusal = error{ ProcessFdQuotaExceeded, SystemFdQuotaExceeded, SystemResources, OutOfMemory, Unexpected };

/// The refusal one accept errno names, through the projection the completion
/// backends share.
pub fn acceptRefusal(errno: std.posix.E) AcceptRefusal {
    return switch (contract.failureFromErrno(errno)) {
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
        error.SystemResources => error.SystemResources,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unexpected,
    };
}

/// Take one queued connection from a listener its caller saw readable, on a
/// blocking or a nonblocking listener alike. A lost arrival or an empty queue
/// is `would_block`, and a listener that no longer listens is
/// `ConnectionLost`, the listener shutting down.
pub fn acceptQueued(io: std.Io, listener: std.posix.fd_t) (AcceptRefusal || error{ConnectionLost})!ReadyAccept {
    const posix = std.posix;
    const linux_target = builtin.target.os.tag == .linux;
    while (true) {
        io.checkCancel() catch return error.ConnectionLost;
        var address: std.Io.Threaded.PosixAddress = undefined;
        var len: posix.socklen_t = @sizeOf(@TypeOf(address));
        const rc = if (linux_target)
            posix.system.accept4(listener, &address.any, &len, posix.SOCK.CLOEXEC)
        else
            posix.system.accept(listener, &address.any, &len);
        const errno = posix.errno(rc);
        if (errno == .INTR) continue;
        if (acceptPending(errno)) return .would_block;
        if (errno == .INVAL) return error.ConnectionLost;
        if (errno != .SUCCESS) return acceptRefusal(errno);
        const fd: posix.fd_t = @intCast(rc);
        // Linux accept4 creates a blocking, close-on-exec stream. BSD's
        // accept inherits O_NONBLOCK from the listener and needs both flags.
        if (!linux_target) {
            const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
            const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
            if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags & ~nonblock) < 0 or !setCloseOnExec(fd)) {
                _ = std.c.close(fd);
                return .{ .arrival_failed = error.SocketConfigurationFailed };
            }
        }
        return .{ .stream = .{ .socket = .{ .handle = fd, .address = std.Io.Threaded.addressFromPosix(&address) } } };
    }
}

/// Suppress SIGPIPE for Darwin sockets the kqueue backend writes. `SO.NOSIGPIPE`
/// is a BSD socket option that no other platform declares, so the setsockopt is
/// comptime-scoped to Darwin. Linux suppresses SIGPIPE at send time with
/// `MSG_NOSIGNAL` and needs nothing here, and the generic blocking TCP resident
/// still owns its own stream policy. This is `pub` and reached by the public
/// api-surface walk, so the option name must never be analyzed off Darwin.
pub fn setNoSigpipe(fd: i32) bool {
    if (comptime !builtin.target.os.tag.isDarwin()) return true;
    const c = std.c;
    const enable: c_int = 1;
    return c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &enable, @sizeOf(c_int)) >= 0;
}

/// Disable Nagle on a loop connection, dialed or accepted, matching the
/// blocking TCP resident's unconditional stream policy. CapTP frames are
/// small and the protocol does its own batching, so coalescing buys nothing.
/// With Nagle on, a reply written while an earlier reply is still unacked
/// waits out the peer's delayed-ACK timer, which turns a pipelined
/// conversation into one ~40ms round per unit on loopback.
pub fn setNodelay(comptime os: Os, fd: i32) bool {
    switch (os) {
        .darwin => {
            const c = std.c;
            const enable: c_int = 1;
            return c.setsockopt(fd, c.IPPROTO.TCP, std.posix.TCP.NODELAY, &enable, @sizeOf(c_int)) >= 0;
        },
        .linux => {
            const enable: u32 = 1;
            const rc = linux.setsockopt(
                fd,
                linux.IPPROTO.TCP,
                std.posix.TCP.NODELAY,
                std.mem.asBytes(&enable),
                @sizeOf(u32),
            );
            return linux.errno(rc) == .SUCCESS;
        },
    }
}

pub const SendError = error{ WouldBlock, SendFailed };
pub const ReceiveError = error{ WouldBlock, ReceiveFailed };

/// Receive one nonblocking prefix. A zero count is the peer's transport EOF.
/// Transient pressure remains distinct from terminal failure.
pub fn receiveNonblocking(fd: i32, bytes: []u8) ReceiveError!usize {
    while (true) {
        if (builtin.target.os.tag == .linux) {
            const rc = linux.recvfrom(fd, bytes.ptr, bytes.len, linux.MSG.DONTWAIT, null, null);
            return switch (linux.errno(rc)) {
                .SUCCESS => @intCast(rc),
                .AGAIN => error.WouldBlock,
                .INTR => continue,
                else => error.ReceiveFailed,
            };
        }
        const rc = std.c.recv(fd, bytes.ptr, bytes.len, std.c.MSG.DONTWAIT);
        if (rc >= 0) return @intCast(rc);
        return switch (std.c.errno(rc)) {
            .AGAIN => error.WouldBlock,
            .INTR => continue,
            else => error.ReceiveFailed,
        };
    }
}

/// Send one nonblocking prefix without allowing a torn-down socket to raise
/// SIGPIPE. Platform syscall details stay in the socket layer. Transport
/// residents see only progress, transient pressure, or terminal failure.
pub fn sendNonblocking(fd: i32, bytes: []const u8) SendError!usize {
    while (true) {
        if (builtin.target.os.tag == .linux) {
            const rc = linux.sendto(
                fd,
                bytes.ptr,
                bytes.len,
                linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL,
                null,
                0,
            );
            return switch (linux.errno(rc)) {
                .SUCCESS => @intCast(rc),
                .AGAIN => error.WouldBlock,
                .INTR => continue,
                else => error.SendFailed,
            };
        }
        const rc = std.c.send(fd, bytes.ptr, bytes.len, std.c.MSG.DONTWAIT);
        if (rc >= 0) return @intCast(rc);
        return switch (std.c.errno(rc)) {
            .AGAIN => error.WouldBlock,
            .INTR => continue,
            else => error.SendFailed,
        };
    }
}

const af_inet: c_uint = 2;
const sock_stream: c_uint = 1;

// socket(2) / close(2) are not re-exported as public from std.c; Darwin needs
// the declarations. Linux helpers use `linux.*` instead and never call these.
extern "c" fn socket(domain: c_uint, sock_type: c_uint, protocol: c_uint) c_int;
extern "c" fn close(fd: c_int) c_int;

fn openStream(comptime os: Os) !i32 {
    switch (os) {
        .darwin => {
            const fd = socket(af_inet, sock_stream, 0);
            if (fd < 0) return error.SocketFailed;
            if (!setCloseOnExec(fd)) {
                closeFd(os, fd);
                return error.SocketFailed;
            }
            return fd;
        },
        .linux => {
            const fd_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
            try checkLinux(fd_rc, error.SocketFailed);
            return @intCast(fd_rc);
        },
    }
}

/// Darwin's socket(2) and accept(2) take no CLOEXEC flag, so the descriptor
/// flag is set after creation (the kqueue backend does the same for each
/// accepted socket). Linux passes `SOCK_CLOEXEC` to socket(2) and accept(2),
/// so a program that forks never hands a child this process's peer sockets.
pub fn setCloseOnExec(fd: i32) bool {
    const c = std.c;
    const fd_cloexec: c_int = 1;
    return c.fcntl(fd, c.F.SETFD, fd_cloexec) >= 0;
}

fn setReuseAddr(comptime os: Os, fd: i32) !void {
    switch (os) {
        .darwin => {
            const c = std.c;
            const enable: c_int = 1;
            if (c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &enable, @sizeOf(c_int)) < 0)
                return error.SocketFailed;
        },
        .linux => {
            const enable: u32 = 1;
            try checkLinux(linux.setsockopt(
                fd,
                linux.SOL.SOCKET,
                linux.SO.REUSEADDR,
                std.mem.asBytes(&enable),
                @sizeOf(u32),
            ), error.SocketFailed);
        },
    }
}

fn bind(comptime os: Os, fd: i32, addr: *SockaddrIn(os)) !void {
    switch (os) {
        .darwin => {
            const c = std.c;
            if (c.bind(fd, @ptrCast(addr), @sizeOf(SockaddrIn(os))) < 0) {
                // Name the one actionable fault, exactly as the Linux arm
                // does: a caller retrying a pinned-port restart must tell
                // "held" from a fatal misconfig.
                if (c._errno().* == @backingInt(c.E.ADDRINUSE)) return error.AddressInUse;
                return error.BindFailed;
            }
        },
        .linux => {
            try checkLinux(linux.bind(fd, @ptrCast(addr), @sizeOf(SockaddrIn(os))), error.BindFailed);
        },
    }
}

fn listen(comptime os: Os, fd: i32, backlog: u31) !void {
    switch (os) {
        .darwin => {
            const c = std.c;
            if (c.listen(fd, backlog) < 0) return error.ListenFailed;
        },
        .linux => {
            try checkLinux(linux.listen(fd, backlog), error.ListenFailed);
        },
    }
}

fn closeFd(comptime os: Os, fd: i32) void {
    switch (os) {
        .darwin => _ = close(fd),
        .linux => _ = linux.close(fd),
    }
}

/// The typed setup-fault set both OS siblings speak: the actionable errno axis
/// plus the per-operation fallback. `checkLinux` takes the operation's
/// fallback so both siblings name the syscall that failed (ADR-0030, contract 1).
const CheckError = error{
    AddressInUse,
    PermissionDenied,
    AddressNotAvailable,
    SocketFailed,
    BindFailed,
    ListenFailed,
};

fn checkLinux(rc: usize, comptime fallback: CheckError) CheckError!void {
    return switch (linux.errno(rc)) {
        .SUCCESS => {},
        // Name the actionable bind/listen faults so openListener's caller can
        // tell "my prior socket is in TIME_WAIT / a squatter holds the port"
        // (retry on another port) from a fatal misconfig (fail hard), the
        // decision a clear-keyed-tcp restart and a reconnecting client must make
        // (ADR-0030). Everything else names the operation that failed.
        .ADDRINUSE => error.AddressInUse,
        .ACCES => error.PermissionDenied,
        .ADDRNOTAVAIL => error.AddressNotAvailable,
        else => fallback,
    };
}

pub const white_box = if (builtin.is_test and builtin.target.os.tag == .linux) struct {
    pub fn nodelayEnabled(fd: i32) bool {
        var value: u32 = 0;
        var len: u32 = @sizeOf(u32);
        const rc = linux.getsockopt(
            fd,
            linux.IPPROTO.TCP,
            std.posix.TCP.NODELAY,
            std.mem.asBytes(&value),
            &len,
        );
        return linux.errno(rc) == .SUCCESS and value != 0;
    }
} else struct {};
