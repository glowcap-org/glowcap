//! One session's wait for the Host's memory, and every step it takes. The
//! steps are the table the wait laws prove
//! (`test/driver/memory_wait_laws/LAWS.bend`), and nothing else moves a wait.

/// What a session waits for, and whether a patience boundary has measured
/// the wait. The Host may end a session only for a wait that began before
/// one boundary and still stands at the next (`isDue`).
pub const Wait = enum(u3) {
    /// Nothing of this session's is refused.
    idle,
    /// A buffer the Host needs to move the session's bytes was refused, and
    /// no boundary has passed since.
    buffer_since,
    /// The buffer was still refused at a boundary.
    buffer_through,
    /// Memory refused the session's input, and no boundary has passed since.
    input_since,
    /// The input was still refused at a boundary.
    input_through,

    /// Memory refused the session's input. A wait already measured keeps
    /// its measure, and a wait for a buffer becomes the input's, which only
    /// a frame read ends.
    pub fn inputRefused(self: Wait) Wait {
        return switch (self) {
            .idle, .buffer_since, .input_since => .input_since,
            .buffer_through, .input_through => .input_through,
        };
    }

    /// A buffer for the session's bytes was refused. A wait that stands is
    /// not started over, however often the buffer is refused.
    pub fn bufferRefused(self: Wait) Wait {
        return if (self == .idle) .buffer_since else self;
    }

    /// The buffer was made. A wait for refused input goes on.
    pub fn bufferMade(self: Wait) Wait {
        return switch (self) {
            .buffer_since, .buffer_through => .idle,
            .idle, .input_since, .input_through => self,
        };
    }

    /// A patience boundary passed.
    pub fn measured(self: Wait) Wait {
        return switch (self) {
            .buffer_since => .buffer_through,
            .input_since => .input_through,
            .idle, .buffer_through, .input_through => self,
        };
    }

    /// The Host ended a session for the waits a boundary had measured, so
    /// those start over. A wait that began since keeps its place.
    pub fn restarted(self: Wait) Wait {
        return if (self.isDue()) .idle else self;
    }

    /// Whether the wait has outlasted a patience.
    pub fn isDue(self: Wait) bool {
        return self == .buffer_through or self == .input_through;
    }
};
