//! Discover the publication hosted by the holder of a reciprocal DM inbox.
pub const READ: &str = "standingThread";
/// Workspace method returning a reader restricted to that exact route.
pub const READER: &str = "direct-thread-reader";
/// Workspace method that sets the publication the local inbox answers.
pub const PUBLISH: &str = "publish-direct-thread";

/// Withdraw the exact watch if the route still names it.
pub const WITHDRAW: &str = "withdraw-direct-thread";
