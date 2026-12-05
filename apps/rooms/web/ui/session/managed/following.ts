// The page holds each live object a view wants once, however many views want
// it. The store knows no kind: a copy is the state text the session sent, and
// the view that wants the object reads it. One handle and one read loop serve
// an object for as long as someone wants it. A stop ends the loop. A host that
// could not be reached may be reached later, so that stop is asked again on
// its own, at a wait that doubles to a bound while nobody asks sooner. Any
// other stop the session does not remember, and a refusal, wait for a person
// to ask again. A handle belongs to the link it was opened
// over: a new link frees the old handles and asks again over itself. A handle
// is asked for with or without the calling of controls, as the access allows
// when it is asked, and asked again when that changes. An object under another
// is asked for through the whole copy of that one the session holds, the only
// copy that holds every number its share shows, so it waits to be asked until
// that parent is wanted and its loop has a copy, or its stop is one the
// session keeps.
import * as z from "zod/mini";
import {
	FOLLOW_DEPTHS,
	FOLLOW_PASSING_STOPS,
	FOLLOW_REMEMBERED_STOPS,
	FOLLOW_STOPS,
} from "../../../../lib/application_data.ts";
import { managedSessionText as managedText } from "../../../../lib/text/managed_session.ts";
import { invariant } from "../../../../lib/invariant.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import type { RoomsManagedFollow } from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { type LinkPort, type Stamp, stampOf } from "./link_port.ts";

/** How much of what its share shows a follower asks for. */
export type Depth = (typeof FOLLOW_DEPTHS)[number];
/** Why a follow stopped, as the session says it. */
export type StopWord = (typeof FOLLOW_STOPS)[number];

/** What a view wants followed, at a depth: the object a line links, read as
 * `kind`, or one reached from it by the steps `under`. */
export interface Wanted {
	readonly kind: string;
	readonly link: string;
	readonly depth: Depth;
	readonly under: readonly Opened[];
}
/** One step from an object to the one it opened under `number`, read as `kind`. */
export interface Opened {
	readonly number: number;
	readonly kind: string;
	/** The displayed parent from which a person selected this child. */
	readonly selected?: DisplayStamp;
}

export interface DisplayStamp extends Stamp {
	readonly token: string;
}

/** One copy of a followed object, as the session sent it. */
export interface Copy {
	readonly revision: string;
	readonly state: string;
	readonly current?: DisplayStamp;
	readonly children?: DisplayStamp;
}

/** One followed object as the page holds it. */
export type Followed =
	/** No answer yet. */
	| { readonly phase: "asking" }
	/** A copy, and more may come. `calls` is whether the hold that follows it
	 * calls the object's controls. */
	| { readonly phase: "following"; readonly copy: Copy; readonly calls: boolean }
	/** The follow ended, or its host is not asked yet. The copy is the one its
	 * session kept, if it kept one. */
	| { readonly phase: "stopped"; readonly stopped: StopWord; readonly copy: Copy | null }
	/** The session gave no hold, or a read failed, or an answer was unreadable. */
	| { readonly phase: "refused"; readonly reason: string };

/** Runs `run` at the next animation frame. */
export type FrameScheduler = (run: () => void) => void;
/** Runs `run` after `ms` milliseconds, and returns the function that cancels it. */
export type LaterScheduler = (run: () => void, ms: number) => () => void;

/** The first wait before a stop that time may clear is asked about again,
 * and the bound the wait doubles to. */
export const REACH_AGAIN_FIRST_MS = 1_000;
export const REACH_AGAIN_MOST_MS = 30_000;

export function later(run: () => void, ms: number): () => void {
	const timer = setTimeout(run, ms);
	return () => clearTimeout(timer);
}

/** What a refusal says when the session sent an answer this page cannot read. */
const UNREADABLE_ANSWER = managedText.followUnreadable;

/** What the session answers a read with: nothing new, or a view. */
const ViewSchema = z.nullable(z.strictObject({
	stopped: z.nullable(z.string()),
	copy: z.nullable(z.strictObject({ revision: z.string(), state: z.string() })),
	current: z.nullable(z.string()),
	children: z.nullable(z.string()),
}));

/** One read loop's open hold, or the wait for it. */
type Hold = { readonly kind: "opening" } | {
	readonly kind: "open";
	readonly handle: RoomsManagedFollow;
	readonly stamp: Stamp;
};

/** One read loop. Its identity is what an answer is held against, so an
 * answer that arrives after the loop ended reaches nothing. */
interface Run {
	hold: Hold;
	/** Whether its hold was asked for with the calling of controls. */
	readonly calls: boolean;
	/** Whether this loop read a copy, which the session holds as well. */
	copied: boolean;
}

interface Entry {
	readonly key: string;
	/** The key of the object this one is under, if it is under one. */
	readonly parent: string | null;
	readonly wanted: Wanted;
	wanters: number;
	value: Followed;
	/** The loop that answers for this entry, or null while the entry waits to be asked again. */
	run: Run | null;
	/** Whether the entry waits for the copy of the object it is under before it is asked. */
	waiting: boolean;
	/** Cancels the ask that follows a stop time may clear, while one is set. */
	again: (() => void) | null;
	/** The wait before the next such stop is asked about again. */
	backoff: number;
}

interface Listener {
	readonly changed: () => void;
}

/** One key for each object a view may want, however the wish is built. */
export function keyOf(wanted: Wanted): string {
	const under = wanted.under.map((
		{ number, kind, selected },
	) => [number, kind, selected?.generation, selected?.token]);
	return JSON.stringify([wanted.kind, wanted.link, wanted.depth, under]);
}

/** Keep the parent display bound to a nested object chosen by the reader. */
export function selectedFrom(wanted: Wanted, selected: DisplayStamp | undefined): Wanted {
	const last = wanted.under.at(-1);
	return selected == null || last == null ? wanted : {
		...wanted,
		under: [...wanted.under.slice(0, -1), { ...last, selected }],
	};
}

export function copyOf(followed: Followed | null): Copy | null {
	return followed?.phase === "following" || followed?.phase === "stopped" ? followed.copy : null;
}

/** The key of the copy an object under another is asked through: the whole
 * copy of the object one step up. Null for an object a line links. */
export function parentKey(wanted: Wanted): string | null {
	return wanted.under.length === 0 ? null : keyOf({ ...wanted, depth: "whole", under: wanted.under.slice(0, -1) });
}

/** The stop word `word` names, or null when this page has no such word. */
function stopWord(word: string): StopWord | null {
	return FOLLOW_STOPS.find((known) => known === word) ?? null;
}

/** Whether the session keeps the stop and answers the next ask from it, so
 * asking again changes nothing. */
function remembered(word: StopWord): boolean {
	return FOLLOW_REMEMBERED_STOPS.some((known) => known === word);
}

/** Whether time alone may clear the stop. The session runs no clock for a
 * follow, so this page asks again after a wait. */
function passes(word: StopWord): boolean {
	return FOLLOW_PASSING_STOPS.some((known) => known === word);
}

/** Whether a later ask can change what the value says. */
function settled(value: Followed): boolean {
	return value.phase === "stopped" && remembered(value.stopped);
}

export class ManagedFollowing {
	readonly #port: LinkPort;
	readonly #calls: () => boolean;
	readonly #frame: FrameScheduler;
	readonly #later: LaterScheduler;
	readonly #entries = new Map<string, Entry>();
	readonly #listeners = new Map<string, Set<Listener>>();
	/** The keys whose value changed since the last frame. */
	readonly #dirty = new Set<string>();
	/** Handles released but not yet freed. */
	#releasing = 0;
	#stopped = false;
	/** `calls` says whether the access may call a control now. */
	constructor(
		link: LinkPort,
		calls: () => boolean,
		frame: FrameScheduler = (run) => void requestAnimationFrame(run),
		wait: LaterScheduler = later,
	) {
		this.#port = link;
		this.#calls = calls;
		this.#frame = frame;
		this.#later = wait;
	}
	/** Handles held over the link: each open one and each released one the session has not yet answered. */
	get resources(): number {
		let open = this.#releasing;
		for (const entry of this.#entries.values()) if (entry.run?.hold.kind === "open") open++;
		return open;
	}
	/** Counts one more wanter of `wanted` and starts following it when it is
	 * the first. The function it returns gives that wanter up, once. */
	want(wanted: Wanted): () => void {
		if (this.#stopped) return () => {};
		const key = keyOf(wanted);
		let entry = this.#entries.get(key);
		const first = entry == null;
		if (entry == null) {
			entry = {
				key,
				parent: parentKey(wanted),
				wanted,
				wanters: 0,
				value: { phase: "asking" },
				run: null,
				waiting: false,
				again: null,
				backoff: REACH_AGAIN_FIRST_MS,
			};
			this.#entries.set(key, entry);
		}
		entry.wanters++;
		if (first) this.#begin(entry);
		const wanter = entry;
		let given = false;
		return () => {
			if (given) return;
			given = true;
			this.#unwant(wanter);
		};
	}
	/** The latest value of `wanted`, or null when nobody wants it. */
	read(wanted: Wanted): Followed | null {
		return this.#entries.get(keyOf(wanted))?.value ?? null;
	}
	/** Calls `changed` at most once per animation frame while the value of `wanted` changes. */
	subscribe(wanted: Wanted, changed: () => void): () => void {
		const key = keyOf(wanted);
		const listener: Listener = { changed };
		const listeners = this.#listeners.get(key) ?? new Set<Listener>();
		listeners.add(listener);
		this.#listeners.set(key, listeners);
		return () => {
			listeners.delete(listener);
			if (listeners.size === 0 && this.#listeners.get(key) === listeners) this.#listeners.delete(key);
		};
	}
	/** Asks again for an object whose follow was refused or stopped for a
	 * reason its session does not remember, while somebody still wants it. */
	retry(wanted: Wanted): void {
		const entry = this.#entries.get(keyOf(wanted));
		if (entry == null || entry.run != null) return;
		if (entry.value.phase === "refused" || (entry.value.phase === "stopped" && !settled(entry.value))) {
			this.#begin(entry);
		}
	}
	/** Calls the control the copy of `wanted` names by `control`, over the
	 * hold that follows it. The answer is the control's outcome. A call
	 * refused anywhere rejects with the line that refused it, and changed
	 * nothing. */
	async call(wanted: Wanted, displayed: Copy | null, control: number, verb: string, body: string): Promise<string> {
		const hold = this.#entries.get(keyOf(wanted))?.run?.hold;
		// A value says it calls only while an open hold does, so this is a press
		// that crossed the hold's end.
		const stamp = displayed?.current;
		if (
			hold?.kind !== "open" || stamp == null || stamp.generation !== hold.stamp.generation ||
			!this.#port.isCurrent(stamp)
		) {
			throw new LocalRefusal("live-control-unheld");
		}
		const outcome: unknown = await this.#port.overStamped(
			hold.stamp,
			() => hold.handle.call(stamp.token, control, verb, body),
		);
		invariant(typeof outcome === "string", "the session answers a control's outcome as text");
		return outcome;
	}
	/** The access changed. A hold asked for under what the access could call
	 * then is released and asked for again under what it may call now. */
	admitted(): void {
		const calls = this.#calls();
		for (const entry of this.#entries.values()) {
			if (entry.run == null || entry.run.calls === calls) continue;
			this.#end(entry, true);
			this.#begin(entry);
		}
	}
	/** A new link replaced the old, so every handle opened over it is freed
	 * without a release, and each object that can still change is asked again
	 * over the new one. Its last copy stays visible until the first answer. */
	relink(): void {
		for (const entry of this.#entries.values()) this.#end(entry, false);
		for (const entry of this.#entries.values()) this.#begin(entry);
	}
	/** The page is closing. Every handle is freed and nobody is answered. */
	stop(): void {
		this.#stopped = true;
		for (const entry of this.#entries.values()) this.#end(entry, false);
		this.#entries.clear();
		this.#listeners.clear();
		this.#dirty.clear();
	}

	#unwant(entry: Entry): void {
		if (this.#entries.get(entry.key) !== entry) return;
		entry.wanters--;
		if (entry.wanters > 0) return;
		this.#entries.delete(entry.key);
		this.#dirty.delete(entry.key);
		this.#end(entry, true);
	}

	/** The accepted parent display a child is reached through. */
	#parent(entry: Entry): DisplayStamp | undefined {
		const parent = entry.parent == null ? undefined : this.#entries.get(entry.parent);
		const value = parent?.value;
		if (value == null || value.phase === "asking" || value.phase === "refused") return undefined;
		const selected = entry.wanted.under.at(-1)?.selected ?? value.copy?.children;
		return selected != null && this.#port.isCurrent(selected) ? selected : undefined;
	}

	/** Ask for each object under `parent` that waited for its copy. */
	#reached(parent: Entry): void {
		for (const entry of this.#entries.values()) {
			if (entry.parent === parent.key && entry.waiting) this.#begin(entry);
		}
	}

	#begin(entry: Entry): void {
		if (this.#stopped || entry.run != null) return;
		this.#cancelAgain(entry);
		const selected = entry.wanted.under.at(-1)?.selected;
		if (selected != null && !this.#port.isCurrent(selected)) {
			this.#set(entry, { phase: "refused", reason: managedText.followParentChanged });
			return;
		}
		const parent = this.#parent(entry);
		entry.waiting = entry.parent != null && parent == null;
		if (entry.waiting) return;
		const run: Run = { hold: { kind: "opening" }, calls: this.#calls(), copied: false };
		entry.run = run;
		// A refusal holds no copy to keep in view while the ask is out, and a
		// copy kept in view calls nothing until a hold answers for it.
		if (entry.value.phase === "refused") this.#set(entry, { phase: "asking" });
		else if (entry.value.phase === "following" && entry.value.calls) {
			this.#set(entry, { ...entry.value, calls: false });
		}
		void this.#drive(entry, run, parent);
	}

	/** End the entry's loop. A hold it opened is released first when `release`
	 * says the link it travels is still the one to tell, and freed either way. */
	#end(entry: Entry, release: boolean): void {
		this.#cancelAgain(entry);
		const run = entry.run;
		entry.run = null;
		if (run?.hold.kind === "open") this.#let(run.hold.handle, run.hold.stamp, release);
	}

	#cancelAgain(entry: Entry): void {
		entry.again?.();
		entry.again = null;
	}

	/** Ask again after the entry's wait, which doubles for the next time. A copy
	 * resets it, so a host that answers once starts over at the first wait. */
	#reachAgain(entry: Entry): void {
		const wait = entry.backoff;
		entry.backoff = Math.min(wait * 2, REACH_AGAIN_MOST_MS);
		entry.again = this.#later(() => {
			entry.again = null;
			if (this.#entries.get(entry.key) === entry) this.#begin(entry);
		}, wait);
	}

	#let(handle: RoomsManagedFollow, stamp: Stamp, release: boolean): void {
		if (!release || !this.#port.isCurrent(stamp)) {
			handle.free();
			return;
		}
		this.#releasing++;
		void this.#port.overStamped(stamp, () => handle.release()).catch(() => {
			// best-effort: the session lets a hold nobody reads go after its own
			// deadline, so a release that did not arrive costs that wait.
		}).finally(() => {
			this.#releasing--;
			handle.free();
		});
	}

	#set(entry: Entry, value: Followed): void {
		entry.value = value;
		if (!this.#listeners.has(entry.key)) return;
		if (this.#dirty.size === 0) this.#frame(() => this.#flush());
		this.#dirty.add(entry.key);
	}

	#flush(): void {
		const keys = [...this.#dirty];
		this.#dirty.clear();
		for (const key of keys) for (const listener of [...(this.#listeners.get(key) ?? [])]) listener.changed();
	}

	/** End `run` with a refusal a person will see. A loop that already ended has nobody to tell. */
	#refuse(entry: Entry, run: Run, reason: string): void {
		if (entry.run !== run) return;
		this.#end(entry, true);
		this.#set(entry, { phase: "refused", reason });
	}

	async #drive(entry: Entry, run: Run, parent?: DisplayStamp): Promise<void> {
		const { kind, link, depth, under } = entry.wanted;
		const steps = under.map(({ number, kind }) => [number, kind]);
		let opened: { handle: RoomsManagedFollow; stamp: Stamp };
		try {
			opened = await this.#port.over(async (current) => {
				const handle: RoomsManagedFollow = await current.workspace.liveFollowing(
					kind,
					link,
					depth,
					steps,
					run.calls,
					parent?.token,
				);
				return { handle, stamp: stampOf(current) };
			});
		} catch (error) {
			this.#refuse(entry, run, refusalText(error));
			return;
		}
		if (entry.run !== run) {
			// Nobody wants the answer now, or the link it came over is gone.
			this.#let(opened.handle, opened.stamp, !this.#stopped);
			return;
		}
		const { handle, stamp } = opened;
		run.hold = { kind: "open", handle, stamp };
		while (entry.run === run) {
			let view: z.infer<typeof ViewSchema>;
			try {
				const answer = z.safeParse(ViewSchema, await this.#port.overStamped(stamp, () => handle.read()));
				if (!answer.success) return this.#refuse(entry, run, UNREADABLE_ANSWER);
				view = answer.data;
			} catch (error) {
				// A read the loop's own end refused has nobody to tell, and #refuse
				// says nothing for it.
				this.#refuse(entry, run, refusalText(error));
				return;
			}
			if (entry.run !== run) return;
			if (view == null) continue;
			const copy = view.copy == null ? null : {
				...view.copy,
				...(view.current == null ? {} : { current: { ...stamp, token: view.current } }),
				...(view.children == null ? {} : { children: { ...stamp, token: view.children } }),
			};
			if (view.stopped == null) {
				if (copy == null) continue;
				this.#set(entry, { phase: "following", copy, calls: run.calls && copy.current != null });
				entry.backoff = REACH_AGAIN_FIRST_MS;
				if (!run.copied && copy.children != null) {
					run.copied = true;
					this.#reached(entry);
				}
				continue;
			}
			const stopped = stopWord(view.stopped);
			if (stopped == null) return this.#refuse(entry, run, UNREADABLE_ANSWER);
			this.#end(entry, true);
			this.#set(entry, { phase: "stopped", stopped, copy });
			if (passes(stopped)) this.#reachAgain(entry);
			this.#reached(entry);
		}
	}
}
