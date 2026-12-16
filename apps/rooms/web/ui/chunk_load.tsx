// How a part of the page that is its own chunk arrives. The part holds its
// load as state: not asked for, on its way, arrived, or failed. The helpers
// decide each step, the hook runs them, and `ChunkPending` draws the waiting
// and failed states. React's `lazy` keeps a rejected load for as long as the
// page lives, so a load the reader can ask for again is held here.
import { useEffect, useRef, useState } from "react";
import { LocalRefusal } from "../../lib/text/failure.ts";
import type { LocalRefusalKey } from "../../lib/text/local_refusals.ts";
import { CrashCard } from "./ErrorBoundary.tsx";
import { LoadingSurface } from "./Loading.tsx";

/** A part's chunk: not asked for, on its way, arrived with its component
 * (`Part`), or failed with the cause. Only an open part holds a failure: the
 * reader who opens it later meets a fresh fetch, not an old refusal. */
export type ChunkLoad<Part> =
	| { state: "unfetched" }
	| { state: "loading" }
	| { state: "ready"; Part: Part }
	| { state: "failed"; cause: Error };

/** A load that has not arrived: on its way, or failed. */
export type PendingChunk = Exclude<ChunkLoad<unknown>, { state: "ready" }>;

/** A load that did not arrive: the part's refusal (`refusal`) with the cause
 * attached while the part is open, and nothing fetched while it is closed. */
export function chunkFailed(cause: unknown, open: boolean, refusal: LocalRefusalKey): PendingChunk {
	if (!open) return { state: "unfetched" };
	return { state: "failed", cause: new LocalRefusal(refusal, { cause }) };
}

/** What an attempt's outcome makes of the state: an attempt that is no longer
 * the latest leaves the state as it is. */
export function settleChunk<Part>(
	current: ChunkLoad<Part>,
	attempt: number,
	latest: number,
	outcome: ChunkLoad<Part>,
): ChunkLoad<Part> {
	return attempt === latest ? outcome : current;
}

/** What the part opening or closing asks of the load: a fetch when nothing
 * is fetched or on its way, and a failure forgotten once the part closes. */
export function chunkStep(load: ChunkLoad<unknown>, open: boolean): "fetch" | "forget" | null {
	if (load.state === "unfetched") return "fetch";
	return !open && load.state === "failed" ? "forget" : null;
}

/** Ask `fetch` for a part's chunk once per call of the result, setting each
 * state through `set`: on its way, then arrived, or failed as `refusal` while
 * the part is `open()`. An attempt a later one overtook sets nothing once it
 * settles. The result settles once the attempt does. */
export function chunkAttempts<Part>(
	fetch: () => Promise<{ default: Part }>,
	refusal: LocalRefusalKey,
	open: () => boolean,
	set: (update: (current: ChunkLoad<Part>) => ChunkLoad<Part>) => void,
): () => Promise<void> {
	let latest = 0;
	return () => {
		const attempt = ++latest;
		const settle = (outcome: ChunkLoad<Part>) => set((current) => settleChunk(current, attempt, latest, outcome));
		set(() => ({ state: "loading" }));
		return fetch().then(
			(module) => settle({ state: "ready", Part: module.default }),
			(cause) => settle(chunkFailed(cause, open(), refusal)),
		);
	};
}

/** Hold the chunk `fetch` loads, for a part that is `open` or about to be. A
 * module that has arrived draws in the part's first frame, and a failed fetch,
 * said as `refusal`, can be tried again (`again`). The fetch starts with the
 * hook, so a first open finds the part. */
export function useChunk<Part>(
	fetch: () => Promise<{ default: Part }>,
	open: boolean,
	refusal: LocalRefusalKey,
): { load: ChunkLoad<Part>; again: () => void } {
	const [load, setLoad] = useState<ChunkLoad<Part>>({ state: "unfetched" });
	const now = useRef({ load, open });
	now.current = { load, open };
	const [again] = useState(() => {
		const attempts = chunkAttempts(fetch, refusal, () => now.current.open, setLoad);
		return () => void attempts();
	});
	useEffect(() => {
		const step = chunkStep(now.current.load, open);
		if (step === "fetch") again();
		if (step === "forget") setLoad({ state: "unfetched" });
	}, [open, again]);
	return { load, again };
}

/** What stands in a part's place until it arrives: the loading surface, or
 * the card that says a load failed and asks for it again. The part is named
 * as a reader would (`part`). */
export function ChunkPending({ load, again, part }: {
	load: PendingChunk;
	again: () => void;
	part: string;
}) {
	if (load.state === "failed") return <CrashCard part={part} message={load.cause.message} onRetry={again} />;
	return <LoadingSurface what={part} layout="pane" />;
}
