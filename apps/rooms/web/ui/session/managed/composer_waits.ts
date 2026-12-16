// What the composer waits on after a send or change whose outcome it could not
// tell: the verdict that gives a held send's words back, and the room's copy
// that clears the words a change put back. It holds the files each send posts
// in this tab until its change ends, so whichever way the change gives its
// words back, its files come back with them. Each wait is bounded and ends
// with its purpose.
import * as store from "../../store.ts";
import type { PageProjection } from "../../store/projection.ts";
import type { ChatItem, Conv } from "../../conversation.ts";
import type { ManagedRoomsSession } from "./session.ts";
import type { SentWords } from "../../store/ended_changes.ts";
import { givesWordsBack } from "./sent_words.ts";
import type { ReturnedKind } from "./restore_marks.ts";

type Draft = ReturnType<typeof store.draftFor>;

/** Files a send posted from the box of the conversation `conversation`, by
 * its durable id, at `thread`. */
export interface SentFiles {
	readonly conversation: string;
	readonly thread?: string;
	readonly files: readonly File[];
}

/** What a send's words given back are: those of one that never went out
 * (`unsent`), or of one that may have (`uncertain`). */
export type SentKind = Extract<ReturnedKind, "uncertain" | "unsent">;

/** The composer's waits over `projection` and `session`. A send that ends
 * giving its words back (`givesWordsBack`) and that no wait here holds, as one
 * sent before a reload or one whose box moved on, gives its id, its `words`,
 * the files this tab holds for it, and what its words are to `unclaimed`,
 * unless the page sends it now (`sending`). One another window ended gives
 * back only the files this tab holds, because that window gave its words
 * back. */
export function composerWaits(
	projection: PageProjection,
	session: Pick<ManagedRoomsSession, "effects" | "subscribe" | "pending">,
	sending: (id: string) => boolean,
	unclaimed: (id: string, words: SentWords | undefined, files: SentFiles | undefined, kind: SentKind) => void,
): {
	awaitEnd(id: string, key: string, cleared: Draft, restore: (kind: SentKind) => void): void;
	forgetEnd(id: string): void;
	holdFiles(id: string, files: SentFiles): void;
	clearOnArrival(
		row: Conv,
		thread: string | undefined,
		id: number,
		draft: Draft,
		shows: (line: ChatItem) => boolean,
		clear: () => void,
	): void;
} {
	/** How each send whose change the session still holds puts its words back
	 * into the draft at `key`, by its change, for when it ends giving them
	 * back. One goes when its change ends, however it ends, or its
	 * draft moves on from `cleared`, so there is at most one per change the
	 * session holds. The composer hears session changes only while one waits,
	 * and every end, one listener for its life. */
	const unsentEnds = new Map<string, { key: string; cleared: Draft; restore: (kind: SentKind) => void }>();
	/** The files each send this tab posted holds, by its change, until the
	 * change ends or leaves the session. */
	const sentFiles = new Map<string, SentFiles>();
	session.effects.onEnded((id, ended) => {
		const waiting = unsentEnds.get(id);
		const files = sentFiles.get(id);
		forgetEnd(id);
		forgetFiles(id);
		if (ended.verdict === "elsewhere") {
			if (files != null && !sending(id)) unclaimed(id, undefined, files, "uncertain");
			return;
		}
		if (!givesWordsBack(ended.verdict)) return;
		const kind = ended.verdict === "not-sent" ? "unsent" : "uncertain";
		if (waiting != null) waiting.restore(kind);
		else if (!sending(id)) unclaimed(id, "words" in ended ? ended.words : undefined, files, kind);
	});
	let hearing: (() => void) | null = null;
	/** Hear session changes while a wait or files are held, and stop after. */
	function hear(): void {
		if (unsentEnds.size === 0 && sentFiles.size === 0) {
			hearing?.();
			hearing = null;
			return;
		}
		// A change that leaves the session without a verdict went through, as
		// one finished from the recovery card. Every verdict comes before its
		// change leaves, so the check waits for the turn to end.
		hearing ??= session.subscribe(() => queueMicrotask(prune));
	}
	function awaitEnd(id: string, key: string, cleared: Draft, restore: (kind: SentKind) => void): void {
		prune();
		unsentEnds.set(id, { key, cleared, restore });
		hear();
	}
	function holdFiles(id: string, files: SentFiles): void {
		if (files.files.length === 0) return;
		sentFiles.set(id, files);
		hear();
	}
	function prune(): void {
		for (const [id, waiting] of unsentEnds) {
			if (!session.pending.includes(id) || store.draftFor(projection, waiting.key) !== waiting.cleared) {
				forgetEnd(id);
			}
		}
		for (const id of sentFiles.keys()) if (!session.pending.includes(id) && !sending(id)) forgetFiles(id);
	}
	function forgetEnd(id: string): void {
		if (unsentEnds.delete(id)) hear();
	}
	function forgetFiles(id: string): void {
		if (sentFiles.delete(id)) hear();
	}
	/** Each draft waiting on the room's copy of its change, by draft, with
	 * whether it no longer waits. A draft waits at most once, and stops once it
	 * changes or its line is gone. One subscription serves them while any waits. */
	const arrivals = new Map<string, () => boolean>();
	let watching: (() => void) | null = null;
	function settleArrivals(): void {
		for (const [key, settled] of arrivals) if (settled()) arrivals.delete(key);
		if (arrivals.size !== 0) return;
		watching?.();
		watching = null;
	}
	/** Clear `draft`, whose change's outcome stayed unknown, with `clear` once
	 * the line `id` shows the room's copy of that change (`shows`). Words the
	 * person changed since stay. */
	function clearOnArrival(
		row: Conv,
		thread: string | undefined,
		id: number,
		draft: Draft,
		shows: (line: ChatItem) => boolean,
		clear: () => void,
	): void {
		const key = store.draftKey(row.key, thread);
		/** Whether the draft no longer waits on the line. */
		const settled = (): boolean => {
			const line = store.historyOf(projection, row.key).find((shown) => shown.id === id);
			if (store.draftFor(projection, key) !== draft || line?.kind !== "chat") return true;
			if (!shows(line)) return false;
			clear();
			return true;
		};
		if (settled()) return;
		arrivals.set(key, settled);
		watching ??= projection.subscribe(settleArrivals);
	}
	return { awaitEnd, forgetEnd, holdFiles, clearOnArrival };
}
