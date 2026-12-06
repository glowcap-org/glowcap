//! What a page waits for when it reads a Rooms server over HTTP.

/// How long a page waits for a Rooms server to answer a request the server
/// answers at once, such as `/locator` or `/ui-version`.
pub const ANSWER_TIMEOUT_MS: u32 = 5_000;
