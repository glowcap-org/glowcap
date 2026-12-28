// Delays govern decoration only. Admission, refusal and settled controls never wait.
import {
	Children,
	createElement,
	isValidElement,
	type ReactNode,
	useEffect,
	useMemo,
	useReducer,
	useState,
} from "react";
import { controlInProgress } from "../../lib/text/controls.ts";

const BUSY_DELAY_MS = 400;
const RESULT_MINIMUM_MS = 500;
const SENDING_DELAY_MS = 1000;
const CONNECTION_DELAY_MS = 2000;
/** How long each kind of wait runs before the page says so. The pressed control
 * fades at once, so these are about saying more than that it was pressed. */
export const PRESENTATION = {
	/** A press or a read. Most answer sooner, and a mark that came and went
	 * would be one more thing to read. */
	busy: BUSY_DELAY_MS,
	/** How long a mark stays once it shows, so that it can be read. */
	feedback: RESULT_MINIMUM_MS,
	/** A message, whose words already stand in the log. */
	sending: SENDING_DELAY_MS,
	/** A connection that comes back by itself, with nothing for its reader to
	 * do until it does not. */
	connection: CONNECTION_DELAY_MS,
} as const;
interface PresentationClock {
	now(): number;
	later(work: () => void, ms: number): () => void;
}
const clock: PresentationClock = {
	now: () => performance.now(),
	later: (work, ms) => {
		const timer = setTimeout(work, ms);
		return () => clearTimeout(timer);
	},
};

/** Tokens fence retired timers. Monotonic time also handles a sleeping tab.
 * Completion clears progress immediately. A surface with a success treatment
 * may keep that treatment for `remaining`, never the old running state. */
export class PresentationRun {
	#token: unknown = null;
	#generation = 0;
	#started = 0;
	#shown: number | null = null;
	#cancel: (() => void) | null = null;
	constructor(readonly changed: () => void, readonly time: PresentationClock = clock) {}
	start(token: unknown, delay: number): void {
		if (this.#token === token) return;
		this.close();
		this.#token = token;
		const generation = ++this.#generation;
		this.#started = this.time.now();
		const check = () => {
			if (this.#token !== token || this.#generation !== generation) return;
			const remaining = delay - (this.time.now() - this.#started);
			if (remaining > 0) this.#cancel = this.time.later(check, remaining);
			else {
				this.#shown ??= this.time.now();
				this.#cancel = null;
				this.changed();
			}
		};
		this.#cancel = this.time.later(check, delay);
	}
	visible(token: unknown, delay: number): boolean {
		const visible = this.#token === token && this.time.now() - this.#started >= delay;
		if (visible) this.#shown ??= this.time.now();
		return visible;
	}
	get remaining(): number {
		return this.#shown == null ? 0 : Math.max(0, PRESENTATION.feedback - (this.time.now() - this.#shown));
	}
	close(): void {
		this.#cancel?.();
		this.#cancel = null;
		this.#token = null;
		this.#shown = null;
	}
}

/** A tab that slept past the delay shows a pending wait on return, so only a
 * pending wait listens for the tab becoming visible. Returns the cleanup. */
export function watchVisibility(pending: boolean, wake: () => void, target: EventTarget | undefined): () => void {
	if (!pending || target == null) return () => {};
	target.addEventListener("visibilitychange", wake);
	return () => target.removeEventListener("visibilitychange", wake);
}

export function useProgress(pending: boolean, delay: number = PRESENTATION.busy, identity: unknown = pending): boolean {
	const [, redraw] = useReducer((value: number) => value + 1, 0);
	const run = useMemo(() => new PresentationRun(redraw), []);
	useEffect(() => {
		if (pending) run.start(identity, delay);
		else run.close();
		const unwatch = watchVisibility(pending, redraw, (globalThis as { document?: EventTarget }).document);
		return () => {
			run.close();
			unwatch();
		};
	}, [run, pending, delay, identity]);
	return pending && run.visible(identity, delay);
}

/** `value` as it stood when `running` began, until it ends. The words over a
 * running act name the act that was pressed, though its own effects have since
 * changed what a press would do. */
export function useWhileRunning<T>(value: T, running: boolean): T {
	const [held, setHeld] = useState(value);
	if (!running && held !== value) setHeld(value);
	return running ? held : value;
}

/** `value` once `typed` has rested, so a heading does not change with every
 * letter of a name. Only wording waits. The act itself never does. */
export function useAtRest<T>(value: T, typed: unknown, delay: number = PRESENTATION.busy): T {
	const [shown, setShown] = useState(value);
	useEffect(() => {
		const timer = setTimeout(() => setShown(value), delay);
		return () => clearTimeout(timer);
	}, [value, typed, delay]);
	return shown;
}

interface PressProps<E> {
	disabled: boolean | undefined;
	"aria-disabled"?: true;
	onClick: ((event: E) => void) | undefined;
}
const BUSY_PRESS: PressProps<{ preventDefault(): void }> = Object.freeze({
	disabled: false,
	"aria-disabled": true,
	onClick: (event: { preventDefault(): void }) => event.preventDefault(),
});

/** The press props of a control whose own work is `busy`, to spread last on
 * the control. A busy control is in flight whatever `disabled` says: it keeps
 * the keyboard, wears `aria-disabled`, and drops the click with its default, so
 * a busy submit does not submit. Busy wins over `disabled`, so a caller gives
 * `busy` only to a control the person could otherwise use. Every busy control
 * shares one answer. An idle
 * control gets the caller's `disabled` and its own `onClick`, so a group's
 * in-flight flag bars every control of the group but the pressed one. */
export function busyPress<E extends { preventDefault(): void }>(
	busy: boolean,
	disabled: boolean | undefined,
	onClick: ((event: E) => void) | undefined,
): PressProps<E> {
	return busy ? BUSY_PRESS : { disabled, onClick };
}

interface FieldProps {
	disabled: boolean;
	readOnly?: true;
}
const BUSY_FIELD: FieldProps = Object.freeze({ disabled: false, readOnly: true });
const OPEN_FIELD: FieldProps = Object.freeze({ disabled: false });
const BARRED_FIELD: FieldProps = Object.freeze({ disabled: true });

/** The props of a text field whose form is `busy`, to spread last on the
 * field, as `busyPress` gives a press. A field in flight is read-only and never
 * disabled, so it keeps the
 * keyboard and its text, and Enter in it reaches the form's busy submit, which
 * refuses it. An idle field takes the caller's `disabled` and leaves its
 * `readOnly` alone. Every answer is shared. */
export function busyField(busy: boolean, disabled: boolean | undefined): FieldProps {
	return busy ? BUSY_FIELD : disabled === true ? BARRED_FIELD : OPEN_FIELD;
}

interface ChangeProps<E> {
	disabled: boolean | undefined;
	"aria-disabled"?: true;
	onChange: ((event: E) => void) | undefined;
}
const BUSY_CHANGE: ChangeProps<{ preventDefault(): void }> = Object.freeze({
	disabled: false,
	"aria-disabled": true,
	onChange: (event: { preventDefault(): void }) => event.preventDefault(),
});

/** The change props of a mark whose form is `busy`, as `busyPress` gives a
 * press. A busy mark keeps the keyboard, wears `aria-disabled`, and refuses the
 * change, so the mark goes back. Enter in it reaches the form's busy submit.
 * An idle mark gets the caller's `disabled` and its own `onChange`. */
export function busyChange<E extends { preventDefault(): void }>(
	busy: boolean,
	disabled: boolean | undefined,
	onChange: ((event: E) => void) | undefined,
): ChangeProps<E> {
	return busy ? BUSY_CHANGE : { disabled, onChange };
}

// A mounted, quiet live region announces a delayed wait once. It is outside
// the busy control, whose accessible name continues to name its action.
function controlText(node: ReactNode): string {
	return Children.toArray(node).map((child): string => {
		if (typeof child === "string" || typeof child === "number") return String(child);
		return isValidElement<{ children?: ReactNode }>(child) ? controlText(child.props.children) : "";
	}).join(" ").trim();
}
export function ControlProgress({ active, label }: { active: boolean; label: ReactNode }) {
	return createElement(
		"span",
		{ className: "unseen", role: "status", "aria-atomic": true },
		active ? controlInProgress(controlText(label)) : "",
	);
}
