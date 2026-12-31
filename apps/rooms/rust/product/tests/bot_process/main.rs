//! The Rooms bot as a process: the real `rooms-bot` executable and the
//! scripted harness serve a bot directory against a directory that stands in
//! for the session. Every trigger must end with exactly one reply line, whatever
//! the bot or harness does in between.
#![cfg(test)]
mod acp;
mod adapter;
mod asking;
mod captp;
mod captp_access;
mod captp_action_receipts;
mod captp_actions;
mod captp_ask;
mod captp_background;
mod captp_background_stops;
mod captp_budget;
mod captp_conflict;
mod captp_crashes;
mod captp_dead_verbs;
mod captp_dial_errors;
mod captp_direct;
mod captp_direct_file;
mod captp_external;
mod captp_fetch;
mod captp_full;
mod captp_late_actions;
mod captp_notes;
mod captp_opening;
mod captp_owners;
mod captp_paused;
mod captp_pending;
mod captp_recovery;
mod captp_refusal;
mod captp_reminders;
mod captp_replace_actions;
mod captp_replace_ask;
mod captp_replace_settle;
mod captp_rooms;
mod captp_route;
mod captp_send_wait;
mod captp_session;
mod captp_shared_agent;
mod captp_subagent;
mod captp_tools;
mod captp_workspace;
mod control;
mod crashes;
mod feed;
mod feed_subagents;
mod gating;
mod home;
#[cfg(any(target_os = "linux", target_os = "macos"))]
mod install;
mod kills;
mod leaks;
mod lease;
mod mcp;
mod opens;
mod operations;
mod operator;
mod provenance;
mod rig;
mod sending;
mod session;
#[path = "../session_rig/mod.rs"]
mod session_rig;
mod start;
mod steer_files;
mod thread_acts;
mod thread_chosen;
mod thread_files;
mod thread_gone;
mod thread_lines;
mod thread_send;
mod thread_session;
mod turns;
mod waiting;
#[path = "../../src/bin/rooms-bot/words.rs"]
mod words;
