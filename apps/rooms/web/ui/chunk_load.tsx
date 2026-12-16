// How a part of the page that is its own chunk arrives. The part holds its
// load as state: not asked for, on its way, arrived, or failed. The helpers
// decide each step, `ChunkHold` runs them as the part opens and closes, the
// hook ties it to the part, and `ChunkPending` draws the waiting and failed
// states. React's `lazy` keeps a rejected load for as long as the page lives,
// so a load the reader can ask for again is held here.
import { useEffect, useState } from "react";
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

/** A part's chunk as the part opens and closes, held apart from React so each
 * step can be driven on its own. The fetch starts with the first step, so a
 * first open finds the part, and a failure is forgotten once the part closes. */
export class ChunkHold<Part> {
	#load: ChunkLoad<Part> = { state: "unfetched" };
	#open = false;
	#latest = 0;
	readonly #fetch: () => Promise<{ default: Part }>;
	readonly #refusal: LocalRefusalKey;
	readonly #heard: (load: ChunkLoad<Part>) => void;
	/** Hold what `fetch` loads, said as `refusal` when it fails, telling
	 * `heard` of each change of the load. */
	constructor(
		fetch: () => Promise<{ default: Part }>,
		refusal: LocalRefusalKey,
		heard: (load: ChunkLoad<Part>) => void,
	) {
		this.#fetch = fetch;
		this.#refusal = refusal;
		this.#heard = heard;
	}
	#set(load: ChunkLoad<Part>): void {
		if (load === this.#load) return;
		this.#load = load;
		this.#heard(load);
	}
	/** The load as it stands. */
	get load(): ChunkLoad<Part> {
		return this.#load;
	}
	/** The part is `open` or closed now. Settles once any fetch it starts does. */
	opened(open: boolean): Promise<void> {
		this.#open = open;
		const step = chunkStep(this.#load, open);
		if (step === "fetch") return this.again();
		if (step === "forget") this.#set({ state: "unfetched" });
		return Promise.resolve();
	}
	/** Ask for the chunk: on its way, then arrived, or failed while the part
	 * is open. An attempt a later one overtook sets nothing once it settles,
	 * and the result settles once the attempt does. */
	readonly again = (): Promise<void> => {
		const attempt = ++this.#latest;
		const settle = (outcome: ChunkLoad<Part>) => this.#set(settleChunk(this.#load, attempt, this.#latest, outcome));
		this.#set({ state: "loading" });
		return this.#fetch().then(
			(module) => settle({ state: "ready", Part: module.default }),
			(cause) => settle(chunkFailed(cause, this.#open, this.#refusal)),
		);
	};
}

/** Hold the chunk `fetch` loads, for a part that is `open` or about to be
 * (`ChunkHold`). A module that has arrived draws in the part's first frame,
 * and a failed fetch, said as `refusal`, can be tried again (`again`). */
export function useChunk<Part>(
	fetch: () => Promise<{ default: Part }>,
	open: boolean,
	refusal: LocalRefusalKey,
): { load: ChunkLoad<Part>; again: () => void } {
	const [load, setLoad] = useState<ChunkLoad<Part>>({ state: "unfetched" });
	const [hold] = useState(() => new ChunkHold(fetch, refusal, setLoad));
	useEffect(() => void hold.opened(open), [hold, open]);
	return { load, again: hold.again };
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
