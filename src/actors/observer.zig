//! Freshness of one observed object. The caller owns the value, the clock
//! and the subscription. A ticket is local ordering evidence, never authority.
//! Ask the source whether the read still matches its cursor and scope.
const std = @import("std");

pub const Observer = extern struct {
    generation: u64 = 0,
    started: u64 = 0,
    phase: Phase = .waiting,

    pub const State = enum(u32) { waiting, current, stale, unavailable, closed };
    const Phase = enum(u64) { waiting, reading, current, stale, unavailable, closed, _ };

    /// Start before asking the source. A later attempt supersedes this one.
    /// Exhaustion retires the observer instead of reusing a ticket.
    pub fn begin(self: *align(1) Observer, now: u64) ?u64 {
        if (self.phase == .closed or self.generation == std.math.maxInt(u64)) {
            self.close();
            return null;
        }
        self.generation += 1;
        self.started = now;
        self.phase = .reading;
        return self.generation;
    }

    /// A denial withdraws the value even if content also changed. Only a
    /// current result admits publication. A superseded sample is stale,
    /// even when the observer already holds a newer current view.
    pub fn finish(self: *align(1) Observer, ticket: u64, evidence: Evidence) State {
        if (self.phase != .reading or ticket != self.generation or ticket == 0) return .stale;
        if (!evidence.available) {
            self.phase = .unavailable;
            return .unavailable;
        }
        if (evidence.changed or evidence.resync) {
            self.phase = .stale;
            return .stale;
        }
        self.phase = .current;
        return .current;
    }

    pub const Evidence = struct { available: bool, changed: bool, resync: bool };

    /// A wake, loss of attachment or failed read fences every older reply.
    pub fn invalidate(self: *align(1) Observer) void {
        if (self.phase != .closed) self.phase = .stale;
    }

    pub fn close(self: *align(1) Observer) void {
        self.phase = .closed;
    }

    /// Use the same monotonic units throughout. A clock regression or zero
    /// budget cannot certify a value. Expiry does not require a running timer.
    pub fn state(self: *align(1) const Observer, now: u64, max_age: u64) State {
        return switch (self.phase) {
            .waiting => .waiting,
            .current => if (now >= self.started and now - self.started < max_age) .current else .stale,
            .unavailable => .unavailable,
            .closed => .closed,
            else => .stale,
        };
    }
};
