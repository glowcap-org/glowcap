//! The bot kind's words and bounds for the page's schema, and the states a
//! follower holds, made by the kind's own code.
use super::{HEADER, tuple};
use rooms_application::{
	agents::bot::{self, Bot, Change, Status},
	live::{Controls, Depth, Detail, Follow, Held, Linked, Live, Share, plain::MAX_TITLE_BYTES, transcript},
	word::Word,
};
use serde_json::json;
use std::fmt::Write;

/// The words and bounds, as lines of `application_data.ts`.
pub fn words(text: &mut String) -> Result<(), String> {
	let _ = writeln!(text, "export const BOT_KIND = {};", json!(bot::KIND));
	let _ = writeln!(text, "export const BOT_MAX_NAME_BYTES = {MAX_TITLE_BYTES};");
	let _ = writeln!(text, "export const BOT_MAX_TURNS = {};", bot::MAX_TURNS);
	let words = [Status::Open, Status::Closed, Status::Lost]
		.into_iter()
		.map(|status| match serde_json::to_value(status) {
			Ok(serde_json::Value::String(word)) => Ok(word),
			other => Err(format!("a bot status is a word, not {other:?}")),
		})
		.collect::<Result<Vec<_>, _>>()?;
	tuple(text, "BOT_STATUS_WORDS", words);
	Ok(())
}

/// A bot with the turns `open` lists, then ended as `end` says.
fn built(open: &[u32], end: Option<Status>) -> Result<Bot, String> {
	let refuse = |refusal: bot::Refusal| format!("the sample bot: {refusal}");
	let mut sample = Bot::new("scout".into()).map_err(refuse)?;
	let kind = Word::new(transcript::KIND).ok_or("the transcript kind is a word")?;
	for &reference in open {
		let turn = Linked {
			kind: kind.clone(),
			reference: Held(reference),
		};
		sample.apply(Change::Turn(turn)).map_err(refuse)?;
	}
	if let Some(status) = end {
		sample.apply(Change::End(status)).map_err(refuse)?;
	}
	Ok(sample)
}

/// The states a follower holds, as `lib/generated/bot_sample.ts`.
pub fn samples() -> Result<String, String> {
	let operate = Word::new("operate").ok_or("operate is a word")?;
	let follow = Follow {
		share: Share {
			detail: Detail::Full,
			controls: Controls::new([operate]).ok_or("the sample share's control words")?,
		},
		depth: Depth::Brief,
	};
	let mut text = format!("// {HEADER}\n");
	for (name, said, sample) in [
		(
			"BOT_TWO_TURNS",
			"A bot with two turns open, as its operator's reference shows it.",
			built(&[1, 2], None)?,
		),
		("BOT_IDLE", "A bot with no turn open.", built(&[], None)?),
		(
			"BOT_CLOSED",
			"A bot that stopped, whose list ended.",
			built(&[1], Some(Status::Closed))?,
		),
	] {
		let state = serde_json::to_string(&sample.shown(&follow)).map_err(|e| format!("the sample state: {e}"))?;
		let _ = writeln!(text, "/** {said} */\nexport const {name} = {};", json!(state));
	}
	Ok(text)
}
