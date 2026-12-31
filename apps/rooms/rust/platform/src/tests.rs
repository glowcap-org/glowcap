//! The Rooms clients of `rooms-glowcap`, run over real host connections on this
//! crate's platform. Fixture actors control what the far side answers.
use crate::HostPlatform;
mod archive;
mod attached;
mod conversation;
mod direct;
mod directory;
mod introduction;
mod invitation;
mod manager;
mod membership;
mod publisher;
mod registration;
mod signaling;
mod source;
