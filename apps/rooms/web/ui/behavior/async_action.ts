// One owner for a control's asynchronous work: whether it is running, the
// refusal its work returned or threw, and the way to stop it.
//
// A press starts the work once. A second press while it runs is the same
// press, not another request. The work receives an `AbortSignal` so a stop can
// reach it, and a stopped run reports nothing, because stopping is the
// reader's own answer rather than a failure. A control that goes away never
// repaints. It aborts its run and drops the answer, unless it named somewhere
// to say a late refusal: then the act runs on and its refusal goes there.

import { createContext, createElement, type ReactNode, useContext, useEffect, useLayoutEffect, useState } from "react";
import { refusalText } from "../../../lib/text/failure.ts";

/** Settle one UI action the way every act does: an empty string is
 * success and any other string is a refusal. Expected failures already arrive
 * that way. Adapter/runtime failures can still reject, and a gesture boundary
 * must turn those into something the control can draw instead of leaving an
 * unhandled promise and an ambiguous outcome. */
export async function actionRefusal(action: () => Promise<string>): Promise<string> {
	try {
		return await action();
	} catch (error) {
		return refusalText(error);
	}
}

/** Whether the surface around a control is on screen. One that stays mounted
 * while hidden, such as the sidebar on a phone or a card fading out, says so
 * through `Surface`. */
export const SurfaceShown = createContext(true);

/** Something that can go off screen while its controls stay mounted. One inside
 * another shows only while both do. */
export function Surface({ shown, children }: { shown: boolean; children?: ReactNode }): ReactNode {
	const around = useContext(SurfaceShown);
	return createElement(SurfaceShown.Provider, { value: around && shown }, children);
}

/** Run work immediately and release its owner on every exit, including
 * a synchronous throw before the work returns a promise. */
export async function withCleanup<T>(
	work: () => T | Promise<T>,
	release: () => void,
	refused?: (cause: unknown) => T,
): Promise<T> {
	try {
		return await work();
	} catch (cause) {
		if (!refused) throw cause;
		return refused(cause);
	} finally {
		release();
	}
}

/** A press's work. A non-empty string it returns is its refusal, so a work
 * with an outcome to give does not return it. */
type ActionWork<A extends unknown[]> = (signal: AbortSignal, ...args: A) => Promise<string | void>;

/** Says a refusal that landed after its control went away. */
type LateRefusal = (why: string) => void;

/** A render sees one immutable status. Event handlers keep the same
 * commands across renders. A continuation awaiting a run can read its
 * outcome from the owner even if React has not painted the answer yet. */
export type ActionView<A extends unknown[]> = Pick<ActionRun<A>, "busy" | "why" | "clear" | "cancel" | "run"> & {
	readonly owner: Pick<ActionRun<A>, "run" | "why" | "busy" | "cancel">;
};

export class ActionRun<A extends unknown[]> {
	#running: { controller: AbortController; late?: LateRefusal } | null = null;
	#pending: Promise<void> | null = null;
	#why = "";
	#open = true;
	readonly #work: () => ActionWork<A>;
	readonly #changed: () => void;
	readonly #late: () => LateRefusal | undefined;
	readonly #shown: () => boolean;

	constructor(
		work: () => ActionWork<A>,
		changed: () => void,
		late: () => LateRefusal | undefined = () => undefined,
		shown: () => boolean = () => true,
	) {
		this.#work = work;
		this.#changed = changed;
		this.#late = late;
		this.#shown = shown;
	}

	view(): ActionView<A> {
		return { busy: this.busy, why: this.why, clear: this.clear, cancel: this.cancel, run: this.run, owner: this };
	}

	/** The work is running. Wire it onto the control's `busy`. */
	get busy(): boolean {
		return this.#running != null;
	}

	/** The refusal the last run met, or "" when it met none. */
	get why(): string {
		return this.#why;
	}

	/** Stop requests cancellation. The original worker owns the control until
	 * it drains, including across a development remount. */
	readonly run = (...args: A): Promise<void> => {
		if (this.#pending != null) return this.#pending;
		if (!this.#open) return Promise.resolve();
		const controller = new AbortController();
		this.#why = "";
		// A late refusal is about what this press asked for, so its words are the
		// ones the control had then, whatever its fields hold by the answer.
		const late = this.#late();
		this.#running = { controller, late };
		const work = this.#work();
		const { promise, resolve, reject } = Promise.withResolvers<string | void>();
		const task = this.#pending = promise.then(
			(refusal) => {
				if (typeof refusal === "string" && !controller.signal.aborted) this.#why = refusal;
			},
			(error: unknown) => {
				if (!controller.signal.aborted) this.#why = refusalText(error);
			},
		).finally(() => {
			// A stopped run that settles after a fresh press leaves that press alone.
			if (this.#running?.controller !== controller) return;
			this.#running = null;
			this.#pending = null;
			if (this.#open) this.#changed();
			// A hidden control keeps its refusal for when it is shown again.
			if (this.#why !== "" && !(this.#open && this.#shown())) late?.(this.#why);
		});
		this.#changed();
		try {
			resolve(work(controller.signal, ...args));
		} catch (error) {
			reject(error);
		}
		return task;
	};

	/** Stop the run in flight, if its work listens to the signal. */
	readonly cancel = (): void => this.#running?.controller.abort();

	/** Forget the last refusal, for an edit that answers it. */
	readonly clear = (): void => {
		if (this.#why === "") return;
		this.#why = "";
		this.#changed();
	};

	/** The control went away: repaint nothing after it, and stop the run unless
	 * its refusal still has somewhere to be said. */
	close(): void {
		this.#open = false;
		if (this.#running?.late == null) this.#running?.controller.abort();
	}

	reopen(): void {
		this.#open = true;
	}
}

/** `late` hears a refusal that lands while the control is gone or hidden. An
 * act that changes something kept elsewhere passes one (`useLateRefusal`).
 * `shown` is false while its owner draws the refusal nowhere. */
export function useAsyncAction<A extends unknown[]>(
	work: ActionWork<A>,
	late?: LateRefusal,
	shown = true,
): ActionView<A> {
	const surface = useContext(SurfaceShown);
	const [view, publish] = useState<ActionView<A> | null>(null);
	// A press belongs to the controls on screen. A suspended render may
	// never commit its replacement callbacks or visibility.
	const [{ action, initial, commit }] = useState(() => {
		let active = work;
		let report = late;
		let visible = surface && shown;
		const action: ActionRun<A> = new ActionRun<A>(
			() => active,
			() => publish(action.view()),
			() => report,
			() => visible,
		);
		return {
			action,
			initial: action.view(),
			commit(next: ActionWork<A>, refusal: LateRefusal | undefined, on: boolean) {
				active = next;
				report = refusal;
				visible = on;
			},
		};
	});
	useLayoutEffect(() => commit(work, late, surface && shown), [commit, work, late, surface, shown]);
	useEffect(() => {
		action.reopen();
		return () => action.close();
	}, [action]);
	return view ?? initial;
}
