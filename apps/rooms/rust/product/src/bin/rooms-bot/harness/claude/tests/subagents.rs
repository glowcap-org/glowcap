//! What a subagent does and the answer it hands back, as Claude Code writes
//! them.
use super::*;

#[test]
fn a_subagents_lines_name_the_tool_use_that_began_it() {
	let line =
		r#"{"type":"assistant","parent_tool_use_id":"outer","message":{"content":[{"type":"text","text":"hi"}]}}"#;
	assert_eq!(
		steps(line),
		vec![Step::of(Act::Prose("hi".into())).within(Some("outer"))]
	);
}

#[test]
fn a_subagents_answer_is_its_report_without_the_frame_around_it() {
	let framed = "  <tools-used-before-summary>Read</tools-used-before-summary>\n  \n\
		[Subagent hand-back] The text below is the final report. The report follows:\n  \
		It is in retry.rs.\n\n    let tries = 3;\nagentId: a1 (use SendMessage)\n<usage>tool_uses: 1</usage>";
	assert_eq!(
		report(framed).as_deref(),
		Some("It is in retry.rs.\n\n  let tries = 3;")
	);
	assert_eq!(
		report("hello\nagentId: a1"),
		None,
		"a result with no frame is as it came"
	);
}
