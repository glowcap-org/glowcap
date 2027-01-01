//! What a page, a trace viewer and a Rooms program agree on over HTTP and
//! WebSocket: the name of a page's build, the form of a WebSocket endpoint, the
//! relay envelope, and how long a page waits for an answer.
pub mod build;
pub mod channel;
pub mod relay;

/// How long a page waits for a Rooms server to answer a request the server
/// answers at once, such as `/locator` or `/ui-version`.
pub const ANSWER_TIMEOUT_MS: u32 = 5_000;
