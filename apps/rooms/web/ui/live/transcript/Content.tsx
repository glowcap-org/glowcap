// What a step holds, drawn by the form of its body alone. The step's label
// says what the producer calls it and never decides how it is drawn, so a
// label this page has never seen still draws.
import { liveChildNamed, liveDiffLabel, liveNoOutput, liveTrimmed } from "../../../../lib/text/live_opened.ts";
import type { TranscriptBody, TranscriptEntry } from "../../../../lib/live/transcript.ts";
import { RichText } from "../../message/RichText.tsx";
import { StatusMark } from "../Marks.tsx";
import { Request } from "./Request.tsx";

type Sign = "add" | "remove" | "same" | "hunk" | "note";

/** How a diff line is marked, the way a unified diff says it: by its leading
 * sign, a hunk's header, or a note's backslash. */
function sign(line: string): Sign {
	if (line.startsWith("@@")) return "hunk";
	if (line.startsWith("\\")) return "note";
	if (line.startsWith("+")) return "add";
	if (line.startsWith("-")) return "remove";
	return "same";
}

/** A change's line without its sign, which the gutter draws instead, so a
 * copy of the change is the code. A header and a note are kept whole. */
function code(line: string, mark: Sign): string {
	if (mark === "hunk") return line;
	if (mark === "note") return line.slice(1).trimStart();
	return line.slice(1);
}

/** A diff whose step is named for its file says the path once, in the step's row. */
function Diff({ path, patch, title }: { path: string; patch: string; title: string }) {
	const lines = patch.endsWith("\n") ? patch.slice(0, -1).split("\n") : patch.split("\n");
	return (
		<div className="live-diff" role="group" aria-label={liveDiffLabel}>
			{path !== title && <p className="live-path">{path}</p>}
			<pre>
				{lines.map((line, at) => {
					const mark = sign(line);
					return <span key={at} data-sign={mark}>{code(line, mark) + "\n"}</span>;
				})}
			</pre>
		</div>
	);
}

/** What a tool use was given, when the step's name does not already say it. */
export function exchangeInput(entry: TranscriptEntry, input: string): string | null {
	const given = input.trim();
	return given === "" || given === entry.title ? null : input;
}

/** A tool use: what it was given, then what it gave back, both exactly. */
function Exchange({ input, output, entry }: { input: string; output: string; entry: TranscriptEntry }) {
	const given = exchangeInput(entry, input);
	return (
		<div className="live-exchange">
			{given != null && <pre className="live-input">{given}</pre>}
			{output !== ""
				? <pre className="live-data">{output}</pre>
				: entry.ended != null && <p className="live-aside">{liveNoOutput}</p>}
		</div>
	);
}

function Body({ body, entry }: { body: TranscriptBody; entry: TranscriptEntry }) {
	if ("text" in body) {
		return (
			<div className="live-text">
				<RichText text={body.text} nick="" />
			</div>
		);
	}
	if ("diff" in body) return <Diff path={body.diff.path} patch={body.diff.patch} title={entry.title} />;
	if ("list" in body) {
		return (
			<ul className="live-items">
				{body.list.map((item, at) => (
					<li key={at}>
						<StatusMark status={item.state} />
						<span>{item.text}</span>
					</li>
				))}
			</ul>
		);
	}
	if ("request" in body) return <Request request={body.request} entry={entry} />;
	if ("child" in body) return <p className="live-aside">{liveChildNamed(body.child.kind)}</p>;
	if ("exchange" in body) return <Exchange {...body.exchange} entry={entry} />;
	return <pre className="live-data">{body.data}</pre>;
}

export function Content({ entry }: { entry: TranscriptEntry }) {
	const { content } = entry;
	if (content === "withheld") return null;
	if (content === "trimmed") return <p className="live-aside">{liveTrimmed}</p>;
	return <Body body={content.body} entry={entry} />;
}
