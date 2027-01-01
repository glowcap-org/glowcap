//! Host effects for Rooms services.
//!
//! This crate supplies Tokio scheduling, operating-system entropy, durable
//! filesystem operations, listeners, TLS, WebSocket byte channels, and WebRTC
//! signaling carried through a Rooms directory. It contains no Rooms product
//! or service policy.
pub mod execution;
#[cfg(any(test, feature = "test-support"))]
pub mod loopback;
pub use entropy::OsEntropy;
pub mod entropy;
pub mod serving;
pub mod signaling;
pub mod storage;
#[cfg(test)]
mod tests;
pub mod tls;
pub mod trace;
pub mod websocket;

pub use execution::HostPlatform;
