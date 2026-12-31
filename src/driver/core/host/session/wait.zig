//! One session's wait for the Host's memory. A session can wait for three
//! things at once, and each is marked by itself, so what ends one wait never
//! ends or hurries another. `Wait.after` is the only step a wait takes, and
//! the wait laws prove it (`test/driver/memory_wait_laws/LAWS.bend`).

/// Each cause owns two bits. The two remaining bits of the session's
/// room byte say which directions the Host must offer again.
pub const Wait = packed struct(u6) {
    input: Mark = .none,
    read_buffer: Mark = .none,
    write_buffer: Mark = .none,

    pub const idle: Wait = .{};

    /// What a session waits for.
    pub const Cause = enum {
        /// Memory refused the session's input.
        input,
        /// The buffer its transport reads into, or keeps unread bytes in.
        read_buffer,
        /// The buffer for the wire form of its next sealed frame.
        write_buffer,
    };

    /// How long one cause has been refused, in patience boundaries.
    pub const Mark = enum(u2) {
        /// It is not refused.
        none,
        /// It was refused, and no boundary has passed since.
        since,
        /// It was still refused at a boundary. The Host may end a session for
        /// it at the next one.
        through,

        /// The mark of `cause` once `event` has happened.
        pub fn after(self: Mark, cause: Cause, event: Event) Mark {
            return switch (event) {
                .refused => |refused| if (refused == cause and self == .none) .since else self,
                .ended => |ended| if (ended == cause) .none else self,
                .frame_read => if (cause == .write_buffer) self else .none,
                .measured => if (self == .since) .through else self,
                .restarted => if (self == .through) .none else self,
                .stopped => .none,
            };
        }
    };

    pub const Event = union(enum) {
        /// Memory refused this. A cause that already waits is not started over.
        refused: Cause,
        /// What was refused was given: the buffer was made, or the input no
        /// longer waits for memory.
        ended: Cause,
        /// One of the session's frames was read, which took its input and the
        /// buffer the input was read into. Output still waits for its own.
        frame_read,
        /// A patience boundary passed.
        measured,
        /// The Host ended a session for the waits a boundary had measured, so
        /// those start over. A wait that began since keeps its place.
        restarted,
        /// The limit stopped refusing, or the session ended.
        stopped,
    };

    pub fn mark(self: Wait, cause: Cause) Mark {
        return switch (cause) {
            .input => self.input,
            .read_buffer => self.read_buffer,
            .write_buffer => self.write_buffer,
        };
    }

    pub fn after(self: Wait, event: Event) Wait {
        return .{
            .input = self.input.after(.input, event),
            .read_buffer = self.read_buffer.after(.read_buffer, event),
            .write_buffer = self.write_buffer.after(.write_buffer, event),
        };
    }

    pub fn isIdle(self: Wait) bool {
        return self == idle;
    }

    pub fn inputDue(self: Wait) bool {
        return self.input == .through or self.read_buffer == .through;
    }

    pub fn isDue(self: Wait) bool {
        return self.inputDue() or self.write_buffer == .through;
    }
};
