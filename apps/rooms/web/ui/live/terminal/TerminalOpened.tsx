// A command in the opened view: what it printed as its terminal shows it,
// oldest row first, then the status line at the foot. The body is the
// terminal, edge to edge. A reader whose copy holds the command's control
// types into it with a click or Tab, from before it prints anything.
// A note at its top says when the copy keeps the output back, when the source
// gave up the earliest output, and when there are no rows to show.
import { terminalStopRefused } from "../../../../lib/text/live.ts";
import { type CSSProperties, type RefObject, useLayoutEffect, useMemo, useRef, useState } from "react";
import {
	TERMINAL_INPUT_VERB,
	TERMINAL_LINES_WORD,
	TERMINAL_PALETTE_WORD,
	TERMINAL_RGB_WORD,
	TERMINAL_STOP_VERB,
	TERMINAL_WITHHELD_WORD,
} from "../../../../lib/generated/application_data.ts";
import {
	liveOutputCleared,
	liveOutputGone,
	liveOutputNone,
	liveOutputNotYet,
	liveOutputWithheld,
	liveTypeName,
} from "../../../../lib/text/live_opened.ts";
import { Clamp } from "../../controls/Clamp.tsx";
import { ControlRefused, useControl } from "../control.tsx";
import type { LiveDrawn } from "../kind.ts";
import { LiveStatus } from "../LiveStatus.tsx";
import type { TerminalDrawing, TerminalLine, TerminalPaint } from "./drawing.ts";
import { keyBytes, textBytes } from "./keys.ts";
import { terminalProgress, terminalStatusText } from "./status.ts";
import { useTyping } from "./typing.ts";

/** The command the terminal runs, as it was asked, held to the lines its
 * place gives it with the rest a press away. */
export function TerminalCommand({ value }: LiveDrawn<TerminalDrawing>) {
	return <Clamp>{value.command}</Clamp>;
}

export function TerminalStatus({ value, call }: LiveDrawn<TerminalDrawing>) {
	const stop = useControl(call, value.control, TERMINAL_STOP_VERB, terminalStopRefused);
	return (
		<LiveStatus
			progress={terminalProgress(value.status)}
			said={terminalStatusText(value.status)}
			stop={stop}
			title={value.title}
		/>
	);
}

/** The CSS color of `paint`. The sixteen a theme sets are the page's own. */
function color(paint: TerminalPaint): string {
	if (paint === "ink") return "var(--ink)";
	if (paint === "paper") return "var(--paper)";
	if (TERMINAL_PALETTE_WORD in paint) return `var(--terminal-${paint[TERMINAL_PALETTE_WORD]})`;
	return paint[TERMINAL_RGB_WORD];
}

/** A run's or row's style, with the ink and ground a dim run mixes. */
type RunStyle = CSSProperties & { "--run-ink"?: string; "--run-paper"?: string };

/** A row's own ground, which its runs without one are drawn on. */
function rowGround(paper: string): RunStyle {
	return { background: paper, "--run-paper": paper };
}

function Row({ line }: { line: TerminalLine }) {
	return (
		<span className="live-terminal-row" style={line.rest == null ? undefined : rowGround(color(line.rest))}>
			{line.runs.map((run, at) => {
				if (run.ink == null && run.paper == null && run.marks.length === 0) return run.text;
				const ink = run.ink == null ? undefined : color(run.ink);
				const paper = run.paper == null ? undefined : color(run.paper);
				// A dim run hands its ink to the stylesheet, which mixes it
				// toward the ground it is drawn on (`live-terminal.css`).
				const dim = run.marks.includes("dim");
				const style: RunStyle = {
					color: dim ? undefined : ink,
					"--run-ink": dim ? ink : undefined,
					background: paper,
					"--run-paper": paper,
				};
				return (
					<span key={at} style={style} data-marks={run.marks.length === 0 ? undefined : run.marks.join(" ")}>
						{run.text}
					</span>
				);
			})}
		</span>
	);
}

/** The rows a drawing holds, each keyed by its place among every row the
 * command printed: `gone` rows before the first. Once the oldest rows are
 * trimmed, a repaint keeps the node of every row still shown and adds only the
 * new one. A reader typing hears the new row or the text typed into a row, and
 * not every row again. */
export function terminalRows(lines: readonly TerminalLine[], gone: number) {
	return lines.map((line, at) => <Row key={gone + at} line={line} />);
}

/** What stands in for rows a drawing has none of. */
function blank(printed: boolean, running: boolean): string {
	if (printed) return liveOutputCleared;
	return running ? liveOutputNotYet : liveOutputNone;
}

/** Where a reader's keys go: a field off to the side of the rows, so a
 * phone raises its keyboard, an input method composes, and a screen reader
 * hears a field it can type into. What reaches the field goes to the command
 * and leaves the field empty. When the command ends under the reader's keys,
 * focus stays with the terminal's region. */
function TypingField(
	{ type, title, field, onHeard }: {
		type: (typed: string) => void;
		title: string;
		field: RefObject<HTMLTextAreaElement | null>;
		onHeard: (heard: boolean) => void;
	},
) {
	useLayoutEffect(() => {
		const element = field.current;
		return () => {
			if (element == null || element !== document.activeElement) return;
			element.closest<HTMLElement>(".live-scroll")?.focus({ preventScroll: true });
		};
	}, [field]);
	const send = (element: HTMLTextAreaElement) => {
		if (element.value === "") return;
		type(textBytes(element.value));
		element.value = "";
	};
	return (
		<textarea
			ref={field}
			className="live-type"
			aria-label={liveTypeName(title)}
			rows={1}
			autoCapitalize="off"
			autoComplete="off"
			autoCorrect="off"
			spellCheck={false}
			onFocus={() => onHeard(true)}
			onBlur={() => onHeard(false)}
			onKeyDown={(event) => {
				const { key, ctrlKey, altKey, shiftKey, metaKey, nativeEvent } = event;
				const altGraph = event.getModifierState("AltGraph");
				const isComposing = nativeEvent.isComposing;
				const bytes = keyBytes({ key, ctrlKey, altKey, shiftKey, metaKey, altGraph, isComposing });
				if (bytes == null) return;
				event.preventDefault();
				type(bytes);
			}}
			onInput={(event) => {
				const { nativeEvent } = event;
				if (nativeEvent instanceof InputEvent && nativeEvent.isComposing) return;
				send(event.currentTarget);
			}}
			onCompositionEnd={(event) => send(event.currentTarget)}
			onPaste={(event) => {
				event.preventDefault();
				type(textBytes(event.clipboardData.getData("text")));
			}}
		/>
	);
}

export function TerminalBody({ value, call }: LiveDrawn<TerminalDrawing>) {
	const typing = useControl(call, value.control, TERMINAL_INPUT_VERB);
	const type = useTyping(typing);
	const field = useRef<HTMLTextAreaElement>(null);
	const [heard, setHeard] = useState(false);
	const drawn = value.output === TERMINAL_WITHHELD_WORD ? null : value.output[TERMINAL_LINES_WORD];
	const lines = drawn?.lines;
	const first = drawn?.gone ?? 0;
	// A call re-renders the body, and the rows stay as they were.
	const rows = useMemo(() => lines == null ? undefined : terminalRows(lines, first), [lines, first]);
	if (drawn == null) return <p className="live-missing">{liveOutputWithheld}</p>;
	const { gone, printed } = drawn;
	const notes = [
		gone > 0 ? liveOutputGone : null,
		drawn.lines.length === 0 ? blank(printed, value.status === "running") : null,
	].filter((note) => note != null);
	return (
		<>
			{notes.length > 0 && <p className="live-missing">{notes.join(" ")}</p>}
			{(type != null || drawn.lines.length > 0) && (
				<pre
					className="live-terminal"
					data-typing={type == null ? undefined : ""}
					aria-live={type != null && heard ? "polite" : undefined}
					onClick={type == null ? undefined : () => {
						// A click types there, and a selection stays to be copied.
						if (document.getSelection()?.isCollapsed === false) return;
						field.current?.focus({ preventScroll: true });
					}}
				>
					{rows}
				</pre>
			)}
			{type != null && <TypingField type={type} title={value.title} field={field} onHeard={setHeard} />}
			<ControlRefused press={typing} />
		</>
	);
}
