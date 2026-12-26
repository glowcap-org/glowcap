//! Closed vocabulary for the relay reactor's polled subjects and listener
//! lifecycle slot. The reactor owns transitions. These types make its
//! mutually exclusive states explicit.

pub fn PollSubject(comptime ListenerSetup: type, comptime ListenerState: type) type {
    return union(enum) {
        wake,
        /// Freed only after the reactor has stopped polling it.
        listener_setup: *ListenerSetup,
        /// Freed only after the reactor has marked it retired.
        listener: *ListenerState,
        /// A connection id, never a pointer. A cancelled dial frees its
        /// unclaimed connection from another thread while the reactor polls,
        /// so the reactor looks the id up again under the runtime lock.
        connection: u64,
    };
}

pub fn ListenerSlot(comptime ListenerSetup: type, comptime ListenerState: type) type {
    return union(enum) {
        empty,
        starting: *ListenerSetup,
        active: *ListenerState,
    };
}
