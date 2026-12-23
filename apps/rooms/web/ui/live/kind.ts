// What the page needs to draw one kind of live object. The follow store holds
// state text. A kind turns that text into a title, a drawing for inside a
// line, and a drawing for the opened view. The line's half loads with the
// page, and the opened view's half loads with the opened view, so a kind is
// written as two sets of parts: `defineLineKind` reads the first, and
// `defineKind` reads both.
import { type ComponentType, createElement, type ReactNode } from "react";
import type { TurnPlace } from "../../../lib/live/thread.ts";
import type { IconName } from "../icons.tsx";
import type { Opened, Wanted } from "../session/managed/following.ts";
import type { Frame } from "./frame.ts";
import type { ProgressWord } from "./Marks.tsx";

/** Calls a control a copy names: its number, the kind's verb for it, and what
 * the verb takes. The answer is the control's outcome. A refused call
 * rejects with the line that refused it. */
export type LiveCall = (control: number, verb: string, body: string) => Promise<string>;

/** What a drawing in the opened view reaches beneath its object: how an
 * object opened there stands, and the way to open it in a card of its own
 * over this one. */
export interface LiveUnder {
	/** The open parent through which a linked record can be followed whole. */
	readonly parent?: Wanted | null;
	/** The current conversation's publication, available to a closed turn
	 * whose transcript never linked its session. */
	readonly sessionFallback?: ReactNode;
	/** Whether this opened view can draw a kind linked by the object. */
	draws(word: string): boolean;
	/** How the object opened at `opened` stands, followed at the brief depth
	 * while the component that calls this is drawn, or null when this page
	 * draws no such kind. A hook. */
	useStanding(opened: Opened): Frame | null;
	/** Open over this view and give focus back to the opener when closed.
	 * A turn opened from its session uses its own public line for acts. */
	open(opened: Opened, opener: HTMLElement, turn?: TurnPlace | null, publicWatch?: boolean): void;
}

/** One copy of an object, read for a line. */
export interface LiveLineReading {
	/** The opened view's title. */
	readonly title: string;
	/** How the object stands, in the words its own card uses. */
	readonly stands: string;
	/** How the work stands, which the opened view's title is marked with. */
	readonly progress: ProgressWord;
	/** The step the work is on while it goes on, or null when it names none. */
	readonly now: LiveStep | null;
	/** What stands in a line: the card, the words the object gives a line
	 * that has none of its own, and the words it said last, which a view
	 * that lists it away from its line reads after the work ends. */
	readonly line: {
		readonly card: ReactNode;
		readonly words: string | null;
		readonly said: string | null;
	};
}

/** One copy of an object, read once and drawn both ways. */
export interface LiveReading extends LiveLineReading {
	/** What stands in the opened view. */
	readonly opened: {
		/** The title, or null when the line's title stands. */
		readonly title: ReactNode;
		/** Where the rest of a title cut before it reached the page is, or
		 * null when the title holds all of what it names. */
		readonly rest: ReactNode;
		/** Exactly what the object is, under the title and staying with it,
		 * such as the command a terminal runs, or null when the title says
		 * enough. */
		readonly detail: ReactNode;
		/** What a reader sets on the object, in the head before the dismiss,
		 * as a conversation's header holds its own, or null. */
		readonly settings: ReactNode;
		/** Scrolls under the title, oldest first. */
		readonly body: ReactNode;
		/** What a reader sends the object, fixed under the record, or null. */
		readonly compose: ReactNode;
		/** How the work stands, fixed at the view's foot. */
		readonly status: ReactNode;
		/** What the scrolling region holds, as its accessible name. */
		readonly label: string;
	};
}

/** A step as its producer calls it, its name, and whether that name reads
 * as code. */
export interface LiveStep {
	readonly label: string;
	readonly title: string;
	readonly code: boolean;
}

/** What the page knows of one kind, read as `Reading`: a whole reading by
 * default, and only a line's by a kind the opened view has not loaded. */
export interface LiveKind<Reading extends LiveLineReading = LiveReading> {
	/** The glyph the opened view's head shows the kind by. */
	readonly icon: IconName;
	/** The opened card's shape, known before any copy is, so nothing moves
	 * when the first one arrives. */
	readonly shape: LiveShape;
	/** The reading of a copy's state text, or null when the page cannot read
	 * it. `call` is how its drawings call a control, or null when this view
	 * calls none, and then they draw none. `under` is how they reach what was
	 * opened beneath the object, or null in a view that opens nothing.
	 * `readOnly` marks a retained copy with no live authority. */
	read(state: string, call: LiveCall | null, under: LiveUnder | null, readOnly?: boolean): Reading | null;
}

/** How an opened card is shaped: as wide as text is read, as wide as the
 * columns its object prints, or as tall and wide as the conversation pane
 * for an object that is itself a conversation. */
export type LiveShape = "read" | "columns" | "conversation";

/** A kind as a line draws it. */
export type LiveLineKind = LiveKind<LiveLineReading>;

/** A kind that reads nothing, for an object this page cannot draw, or cannot
 * draw yet. */
export const UNDRAWN: LiveKind = { icon: "steps", shape: "read", read: () => null };

/** What a drawing of a kind is given: the value, the way to call its
 * controls, and the way to reach what was opened beneath it. */
export interface LiveDrawn<Value> {
	readonly value: Value;
	readonly call: LiveCall | null;
	readonly under: LiveUnder | null;
	readonly readOnly?: boolean;
}

/** What a line draws of a kind. The value a state parses to is private to the row. */
export interface LineParts<Value> {
	parse(state: string): Value | null;
	title(value: Value): string;
	icon: IconName;
	/** The opened card's shape, read width when left out. */
	shape?: LiveShape;
	/** How it stands, in the words its card uses. */
	stands(value: Value): string;
	progress(value: Value): ProgressWord;
	/** The step it is on while it goes on. A kind whose work has no steps leaves it out. */
	now?(value: Value): LiveStep | null;
	Line: ComponentType<LiveDrawn<Value>>;
	words(value: Value): string | null;
	/** The words it said last, whether or not it still works. A kind that says nothing leaves it out. */
	said?(value: Value): string | null;
}

/** What the opened view draws of a kind. */
export interface OpenedParts<Value> {
	/** What the opened view's scrolling region holds. */
	label: string;
	/** The title, for a kind a reader names by where its line stands
	 * (`place.ts`) rather than by its state. Left out, the line's title stands. */
	Title?: ComponentType<LiveDrawn<Value>>;
	/** Where the rest of the title is, for a value whose title was cut short
	 * of what it names (`cut`). A kind whose title is never cut leaves it out. */
	Rest?: ComponentType<LiveDrawn<Value>>;
	/** Whether this value's title was cut short of what it names. */
	cut?(value: Value): boolean;
	/** What the object is, exactly, under its title. A kind whose title says enough leaves it out. */
	Detail?: ComponentType<LiveDrawn<Value>>;
	/** Whether this value has a detail. Left out, every value of a kind with a detail has one. */
	detailed?(value: Value): boolean;
	/** What the object is about beyond its title, who does it and where, and
	 * what a reader sets on it, on the head's top line beside the title. */
	Settings?: ComponentType<LiveDrawn<Value>>;
	Body: ComponentType<LiveDrawn<Value>>;
	/** What a reader sends the object from its own view. Only that view draws
	 * it, so a view that shows this object's status draws no way to send. */
	Compose?: ComponentType<LiveDrawn<Value>>;
	Status: ComponentType<LiveDrawn<Value>>;
}

function lineReading<Value>(
	parts: LineParts<Value>,
	value: Value,
	drawn: LiveDrawn<Value>,
): LiveLineReading {
	const title = parts.title(value);
	const stands = parts.stands(value);
	return {
		title,
		stands,
		progress: parts.progress(value),
		now: parts.now?.(value) ?? null,
		line: {
			card: createElement(parts.Line, drawn),
			words: parts.words(value),
			said: parts.said?.(value) ?? null,
		},
	};
}

/** A kind as a line draws it, from its line's parts. */
export function defineLineKind<Value>(parts: LineParts<Value>): LiveLineKind {
	return {
		icon: parts.icon,
		shape: parts.shape ?? "read",
		read(state, call, under, readOnly) {
			const value = parts.parse(state);
			return value == null ? null : lineReading(parts, value, { value, call, under, readOnly });
		},
	};
}

/** A whole kind, from its line's parts and its opened view's. */
export function defineKind<Value>(line: LineParts<Value>, opened: OpenedParts<Value>): LiveKind {
	return {
		icon: line.icon,
		shape: line.shape ?? "read",
		read(state, call, under, readOnly) {
			const value = line.parse(state);
			if (value == null) return null;
			const drawn = { value, call, under, readOnly };
			return {
				...lineReading(line, value, drawn),
				opened: {
					title: opened.Title == null ? null : createElement(opened.Title, drawn),
					rest: opened.Rest == null || opened.cut?.(value) !== true
						? null
						: createElement(opened.Rest, drawn),
					detail: opened.Detail == null || opened.detailed?.(value) === false
						? null
						: createElement(opened.Detail, drawn),
					settings: opened.Settings == null ? null : createElement(opened.Settings, drawn),
					body: createElement(opened.Body, drawn),
					compose: opened.Compose == null ? null : createElement(opened.Compose, drawn),
					status: createElement(opened.Status, drawn),
					label: opened.label,
				},
			};
		},
	};
}
