//! Host archive composition. Shared execution owns admission and storage order.
pub use rooms_runtime::archive::session::Report;
pub type SessionArchive = rooms_runtime::archive::session::SessionArchive<rooms_platform::HostPlatform>;

#[cfg(test)]
#[cfg(feature = "processes")]
mod file_tests;
#[cfg(test)]
mod tests;
