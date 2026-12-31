//! Private aggregate for the Rust Session scenario families.

#[path = "session_tests/support.rs"]
pub(crate) mod support;

#[path = "session_tests/capabilities.rs"]
mod capabilities;
#[path = "session_tests/codec_values.rs"]
mod codec_values;
#[path = "session_tests/handoff_and_observability.rs"]
mod handoff_and_observability;
#[path = "session_tests/lifecycle.rs"]
mod lifecycle;
#[path = "session_tests/profiles.rs"]
mod profiles;
#[path = "session_tests/promise_arguments.rs"]
mod promise_arguments;
#[path = "session_tests/verbs.rs"]
mod verbs;
#[path = "session_tests/wire_ownership.rs"]
mod wire_ownership;

#[path = "session_tests/reply_ownership.rs"]
mod reply_ownership;

#[path = "session_tests/fetch_custody.rs"]
mod fetch_custody;

#[path = "session_tests/unobserved_custody.rs"]
mod unobserved_custody;

#[path = "session_tests/enliven_gc.rs"]
mod enliven_gc;

#[path = "session_tests/current_session.rs"]
mod current_session;

#[path = "session_tests/shared_ownership.rs"]
mod shared_ownership;

#[path = "session_tests/flush.rs"]
mod flush;

#[path = "session_tests/ending_stream.rs"]
mod ending_stream;

#[path = "session_tests/discarded_input.rs"]
mod discarded_input;

#[path = "session_tests/end_of_stream.rs"]
mod end_of_stream;

#[path = "session_tests/failed_drains.rs"]
mod failed_drains;

#[path = "session_tests/held_input.rs"]
mod held_input;

#[path = "session_tests/memory_wait.rs"]
mod memory_wait;

#[path = "session_tests/pressure_close.rs"]
mod pressure_close;

#[path = "session_tests/close_deadline.rs"]
mod close_deadline;

#[path = "session_tests/far_promises.rs"]
mod far_promises;

#[path = "session_tests/verb_turns.rs"]
mod verb_turns;

#[path = "session_tests/told_failures.rs"]
mod told_failures;

#[path = "session_tests/last_look.rs"]
mod last_look;

#[path = "session_tests/lost_write.rs"]
mod lost_write;

#[path = "session_tests/adopted_dials.rs"]
mod adopted_dials;

#[path = "session_tests/malformed_frames.rs"]
mod malformed_frames;

#[path = "session_tests/failed_takes.rs"]
mod failed_takes;

#[path = "session_tests/refused_feeds.rs"]
mod refused_feeds;

#[path = "session_tests/session_end.rs"]
mod session_end;

#[path = "session_tests/stray_failures.rs"]
mod stray_failures;
