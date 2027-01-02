// One step of a transcript in the opened view. Every step stands on one grid
// the whole record shares: its mark on the rail, what the producer calls it,
// its name, how long it took, and the cue that it opens. What a step holds
// folds under its row, and the row is the one control that opens it. A
// question waiting on the reader, and the failure a failed record ended on,
// open by themselves. A step that works a while shows the tail of what it
// holds until it ends, or the whole of a list, which is how it stands rather
// than output that grows at its foot. One that ends quickly never opens.
// The text the producer marks as its outline is not a row: it reads as prose
// on the voice axis, with room around it. A step that links an object opened
// beneath the record opens that object instead (`Beneath.tsx`). What a
// person asked reads as their line in the conversation (`Asked.tsx`).
import { type ReactNode, useEffect, useId, useState } from "react";
import { useClamped } from "../../controls/Clamp.tsx";
import { flattened } from "../../../../lib/limits.ts";
import { liveDuration } from "../../../../lib/text/live.ts";
import { holdsCode, openRequest, type TranscriptEntry } from "../../../../lib/live/transcript.ts";
import type { LiveUnder } from "../kind.ts";
import { StatusMark } from "../Marks.tsx";
import { Asked } from "./Asked.tsx";
import { openedBy, OpensStep } from "./Beneath.tsx";
import { Content, exchangeInput } from "./Content.tsx";
import { outlinedText } from "./prose.ts";

/** The first line of a step's text, and what follows it. */
type NamedLine = { line: string; rest: string };

/** The first line of `entry`'s text and what follows it, when the name
 * repeats how that line begins, or null. A name may be that line cut short,
 * since a title has a bound and a line has none, and it shows each control
 * or direction character as a space. */
function namedLine(entry: TranscriptEntry): NamedLine | null {
	const content = entry.content;
	if (typeof content !== "object" || !("text" in content.body)) return null;
	const text = content.body.text;
	const plain = flattened(text);
	const start = plain.length - plain.trimStart().length;
	if (!plain.startsWith(entry.title, start)) return null;
	const end = text.indexOf("\n", start + entry.title.length);
	const cut = end === -1 ? text.length : end;
	return { line: text.slice(start, cut).trimEnd(), rest: text.slice(cut).trim() };
}

/** What a row holds under its name, or null when the name says all of it.
 * Text whose first line the name stands for, as `named` gives it, holds only
 * what follows that line. */
function folded(entry: TranscriptEntry, named: NamedLine | null): TranscriptEntry | null {
	const { content } = entry;
	if (content === "withheld") return null;
	if (content !== "trimmed" && "exchange" in content.body) {
		const { input, output } = content.body.exchange;
		return exchangeInput(entry, input) == null && output === "" && entry.ended == null ? null : entry;
	}
	if (named == null) return entry;
	return named.rest === "" ? null : { ...entry, content: { body: { text: named.rest } } };
}

/** How long a step that arrived while the reader watched works before its
 * tail shows. */
const TAIL_AFTER_MS = 500;

/** Whether an active step has worked long enough here to show its tail. The
 * time is this page's own, because a step's moments are the producer's
 * clock. A step already under way when the view opened has. */
function useLingering(active: boolean, arrived: boolean): boolean {
	const [lingering, setLingering] = useState(() => active && !arrived);
	useEffect(() => {
		if (!active || lingering) return;
		const timer = setTimeout(() => setLingering(true), TAIL_AFTER_MS);
		return () => clearTimeout(timer);
	}, [active, lingering]);
	return active && lingering;
}

/** A path held to one line: everything up to its last separator, and its
 * file name, which is kept whole. A name with a space in it is not a path. */
function pathParts(title: string): [string, string] | null {
	if (/\s/.test(title)) return null;
	const cut = title.lastIndexOf("/");
	return cut <= 0 || cut === title.length - 1 ? null : [title.slice(0, cut + 1), title.slice(cut + 1)];
}

/** A name shown whole breaks after its separators rather than mid-word. */
function breakable(text: string): ReactNode {
	const parts = text.split(/(?<=\/)/);
	return parts.map((part, at) => (
		<span key={at}>
			{part}
			{at < parts.length - 1 && <wbr />}
		</span>
	));
}

function Said({ entry }: { entry: TranscriptEntry }) {
	return (
		<li className="live-entry" data-form="said" data-status={entry.status}>
			<StatusMark status={entry.status} said />
			<div className="live-said">
				{namedLine(entry) == null && <strong className="live-entry-title">{entry.title}</strong>}
				<Content entry={entry} />
			</div>
		</li>
	);
}

function Row({ entry, arrived, endedOn }: { entry: TranscriptEntry; arrived: boolean; endedOn: boolean }) {
	const named = namedLine(entry);
	const fold = folded(entry, named);
	// An opened row names its step by the whole line its title stands for.
	const line = named?.line ?? entry.title;
	const [chosen, setChosen] = useState<boolean | null>(null);
	const lingering = useLingering(entry.status === "active", arrived);
	const standsWhole = lingering && fold != null && typeof fold.content === "object" && "list" in fold.content.body;
	const asks = entry.status === "active" && openRequest(entry) != null;
	const open = chosen ?? (fold != null && (asks || standsWhole || endedOn));
	// The tail is shown, never chosen: a press opens the whole step.
	const tail = chosen == null && !open && fold != null && lingering;
	// A fold that showed its tail keeps the tail's shape while it closes, so
	// it folds from the height it stood at. Opening it whole drops the shape.
	const [tailed, setTailed] = useState(!open && tail);
	if (open && tailed) setTailed(false);
	else if (!open && tail && !tailed) setTailed(true);
	const name = open ? line : entry.title;
	const { ref, clamped } = useClamped(name, open);
	// A label held to its column is a cut too, so it opens the row as a long
	// name does, and an opened row shows it whole.
	const { ref: labelRef, clamped: labelClamped } = useClamped(entry.label, open);
	const foldId = useId();
	const path = open ? null : pathParts(entry.title);
	const opens = fold != null || clamped || labelClamped || open || line !== entry.title;
	const took = entry.ended == null ? null : liveDuration(entry.ended - entry.began);
	const cells = (
		<>
			<StatusMark status={entry.status} />
			<span ref={labelRef} className="live-label">{entry.label}</span>
			{path == null
				? (
					<span ref={ref} className="clamp live-entry-title" data-whole={open ? "" : undefined}>
						{breakable(name)}
					</span>
				)
				: (
					// The path's two halves are laid out apart, which a screen
					// reader would hear as a space in it, so it hears the path whole.
					<span className="live-entry-title" data-path="">
						<span className="unseen">{entry.title}</span>
						<span ref={ref} className="live-name-head" aria-hidden="true">{path[0]}</span>
						<span className="live-name-tail" aria-hidden="true">{path[1]}</span>
					</span>
				)}
			{took != null && <span className="live-duration">{took}</span>}
			{opens && (
				<span className="live-cue" aria-hidden="true">
					<span className="clamp-chevron" />
				</span>
			)}
		</>
	);
	return (
		<li
			className="live-entry"
			data-form={entry.content === "withheld" ? "row" : "held"}
			data-code={holdsCode(entry) ? "" : undefined}
			data-status={entry.status}
			data-open={open ? "" : undefined}
			data-tail={tail ? "shown" : tailed ? "" : undefined}
		>
			{opens
				? (
					<button
						type="button"
						className="live-entry-head"
						aria-expanded={open}
						aria-controls={fold == null ? undefined : foldId}
						onClick={() => setChosen(!open)}
					>
						{cells}
					</button>
				)
				: <div className="live-entry-head">{cells}</div>}
			{fold != null && (
				// A closed fold stays drawn so it can open in place, and nothing
				// in it is reached while it is closed.
				<div className="live-fold" id={foldId} inert={!open}>
					<div className="live-fold-in">
						<Content entry={fold} />
					</div>
				</div>
			)}
		</li>
	);
}

/** `endedOn` marks the failure a failed record ended on. `under` reaches
 * what the record opened beneath itself, in a view that opens it. */
export function Step(
	{ entry, arrived, endedOn, under }: {
		entry: TranscriptEntry;
		arrived: boolean;
		endedOn: boolean;
		under: LiveUnder | null;
	},
) {
	if (entry.voice === "person") return <Asked entry={entry} />;
	const opened = openedBy(entry);
	if (opened != null && under != null) {
		return <OpensStep entry={entry} opened={opened} under={under} />;
	}
	return outlinedText(entry) == null
		? <Row entry={entry} arrived={arrived} endedOn={endedOn} />
		: <Said entry={entry} />;
}
