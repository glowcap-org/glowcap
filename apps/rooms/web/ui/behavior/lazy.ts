// How a part of the page that loads late is asked for, kept, and asked for again
// after a failure. The file that draws a late part names its load. A folder's
// `loads.ts` holds the ones more than one file waits for, so they share one
// download.
//
// A part is asked for when the reader opens it. A pointer passing over the way
// to a part, or focus moving across it, opens nothing and fetches nothing.

import { noSubscription } from "../state/subscription.ts";
import { createElement, type FunctionComponent, use, useEffect, useSyncExternalStore } from "react";

const failed = new Set<() => void>();
/** How to forget the load each failure came from. */
const lost = new WeakMap<object, () => void>();
const waiting = new Set<() => void>();

/** Forget every load that failed, so the part that needed it asks again. A
 * boundary calls this as its reader asks to try again. A browser fetches a
 * module again after a failed fetch. One that kept the failure instead answers
 * as before, and the same card comes back. */
export function forgetFailedLoads(): void {
	for (const forget of failed) forget();
	failed.clear();
	for (const again of waiting) again();
}

/** Whether `cause` is a download that did not arrive, as against a part that
 * broke while it drew. */
export function lostLoad(cause: unknown): boolean {
	return typeof cause === "object" && cause !== null && lost.has(cause);
}

/** Forget the one load `cause` came from, as the card that said it failed goes
 * away. Whoever opens that part next asks for it afresh. */
export function forgetLostLoad(cause: object): void {
	lost.get(cause)?.();
}

/** A kept load, and what it brought once that is here. */
export interface Kept<T> {
	(): Promise<T>;
	landed(): T | undefined;
	subscribe(landed: () => void): () => void;
	/** Let the next ask fetch again after a failure. */
	forget(): void;
}

/** A load asked for once and kept. A failed one stays the answer until
 * `forgetFailedLoads`, and the ask after that fetches again. */
export function kept<T>(load: () => Promise<T>): Kept<T> {
	let held: Promise<T> | null = null;
	let here: T | undefined;
	let retry: (() => void) | undefined;
	let landings: Set<() => void> | undefined;
	const subscribe = (landed: () => void) => {
		if (here !== undefined) return noSubscription();
		(landings ??= new Set()).add(landed);
		return () => landings?.delete(landed);
	};
	const ask = () => {
		if (held != null) return held;
		const asked = load().then((value) => {
			here = value;
			if (landings) {
				for (const landed of landings) landed();
				landings = undefined;
			}
			return value;
		}, (cause: unknown) => {
			// Closing an old error card must never discard a newer attempt.
			const forget = () => {
				failed.delete(forget);
				if (held !== asked) return;
				held = null;
				retry = undefined;
			};
			retry = forget;
			if (typeof cause === "object" && cause !== null) lost.set(cause, forget);
			failed.add(forget);
			throw cause;
		});
		held = asked;
		return asked;
	};
	return Object.assign(ask, { landed: () => here, subscribe, forget: () => retry?.() });
}

/** Calls `again` each time the failed loads are forgotten, until the answer
 * is called. */
export function watchForgotten(again: () => void): () => void {
	waiting.add(again);
	return () => waiting.delete(again);
}

/** What a kept load brought, and null until it arrives, whoever asked for it.
 * For a part that leaves its place empty when its download fails: it asks
 * again when the reader of any failed part does, and when it is next drawn. */
export function useArrived<T>(part: Kept<T>): T | null {
	const here = useSyncExternalStore(part.subscribe, part.landed, part.landed);
	useEffect(() => {
		if (here !== undefined) return;
		const ask = () => prefetch(part);
		ask();
		return watchForgotten(ask);
	}, [part, here]);
	return here ?? null;
}

/** The part `of` a module, which arrives with it and is drawn under a
 * `Suspense`, or at once when the module is here. React's `lazy()` keeps a
 * failed load for the life of the page. This one is asked for again once its
 * boundary's reader tries again. */
export function arriving<M, P extends object>(
	load: Kept<M>,
	of: (module: M) => FunctionComponent<P>,
): FunctionComponent<P> {
	return function Arriving(props: P) {
		// A completed prefetch has a synchronous value. Let React track the
		// shared promise only while the module is missing.
		// deno-lint-ignore react-rules-of-hooks -- React permits conditional reads with use.
		const module = load.landed() ?? use(load());
		return createElement(of(module), props);
	};
}

/** Start a load before the part it is for is drawn. */
export function prefetch(load: Kept<unknown>): void {
	// tolerant: a failed prefetch loses only the head start. It is forgotten, so the part fetches again and reports its own failure.
	if (load.landed() === undefined) load().catch(load.forget);
}
