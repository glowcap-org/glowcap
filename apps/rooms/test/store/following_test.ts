// The follow store holds one handle and one read loop per wanted object,
// however many views want it, and ends them when the last view gives up, a
// stop answers, or the link they travel is replaced.
import { assert, assertEquals } from "../assert.ts";
import { LocalRefusal } from "../../lib/text/failure.ts";
import { fakeHandle } from "../support/managed_link.ts";
import { type LinkHandle, linkPort } from "../../web/ui/session/managed/link_port.ts";
import {
	type Followed,
	ManagedFollowing,
	REACH_AGAIN_FIRST_MS,
	REACH_AGAIN_MOST_MS,
	type Wanted,
} from "../../web/ui/session/managed/following.ts";
import type { RoomsManagedFollow, RoomsManagedWorkspace } from "../../../../zig-out/wasm/rooms/rooms_browser.js";

interface View {
	readonly stopped: string | null;
	readonly current: string | null;
	readonly children: string | null;
	readonly copy: { readonly revision: string; readonly state: string } | null;
}
const held = (revision: string | null) => revision == null ? null : { revision, state: `state ${revision}` };
const token = "0:0:0";
const copy = (revision: string): View => ({ stopped: null, current: token, children: token, copy: held(revision) });
const stop = (stopped: string, revision: string | null = null): View => ({
	stopped,
	current: null,
	children: revision == null ? null : token,
	copy: held(revision),
});
const stoppedCopy = (revision: string | null) =>
	revision == null ? null : {
		...held(revision),
		children: { generation: 0, token },
	};

/** A follow whose reads wait for the test to answer them. */
class FakeFollow {
	readonly reads: PromiseWithResolvers<View | null>[] = [];
	readonly called: [string, number, string, string][] = [];
	released = 0;
	freed = 0;
	/** `calls` is whether the store asked for the calling of controls. */
	constructor(readonly calls = false) {}
	readonly handle = fakeHandle<RoomsManagedFollow>({
		read: () => {
			const read = Promise.withResolvers<View | null>();
			this.reads.push(read);
			return read.promise;
		},
		call: (stamp: string, control: number, verb: string, body: string) => {
			this.called.push([stamp, control, verb, body]);
			return this.calls ? Promise.resolve("done") : Promise.reject(new Error("this follow calls nothing"));
		},
		release: () => {
			this.released++;
			return Promise.resolve();
		},
		free: () => {
			this.freed++;
		},
	});
	answer(view: View | null): void {
		this.reads.shift()?.resolve(view);
	}
	fail(error: Error): void {
		this.reads.shift()?.reject(error);
	}
}

const settle = () => new Promise((resume) => setTimeout(resume, 0));
const wanted: Wanted = { kind: "transcript", link: "ocapn://x.tcp-testing-only/s/one", depth: "brief", under: [] };

/** A store over a fake link, the follows it opened, and the frames it was asked for. */
function harness(opening: (follow: FakeFollow) => Promise<void> = () => Promise.resolve()) {
	const follows: FakeFollow[] = [];
	const asked: (string | number)[][] = [];
	const access = { calls: false };
	const workspace = (): RoomsManagedWorkspace =>
		fakeHandle<RoomsManagedWorkspace>({
			liveFollowing: async (
				kind: string,
				link: string,
				depth: string,
				under: [number, string][],
				calls: boolean,
			) => {
				asked.push([kind, link, depth, ...under.flat()]);
				const follow = new FakeFollow(calls);
				follows.push(follow);
				await opening(follow);
				return follow.handle;
			},
		});
	let link: LinkHandle = { generation: 0, workspace: workspace() };
	const port = linkPort({
		current: () => link,
		lost() {},
		available: () => Promise.resolve(false),
		ready: () => Promise.resolve(),
	});
	const frames: (() => void)[] = [];
	const laters: { run: () => void; ms: number; cancelled: boolean }[] = [];
	const store = new ManagedFollowing(port, () => access.calls, (run) => frames.push(run), (run, ms) => {
		const later = { run, ms, cancelled: false };
		laters.push(later);
		return () => {
			later.cancelled = true;
		};
	});
	return {
		store,
		laters,
		access,
		follows,
		asked,
		frames,
		runFrames() {
			for (const run of frames.splice(0)) run();
		},
		replaceLink() {
			link = { generation: link.generation + 1, workspace: workspace() };
		},
	};
}

/** What a store says of a copy followed over a hold that only reads. */
const reads = (revision: string, generation = 0): Followed => ({
	phase: "following",
	copy: {
		revision,
		state: `state ${revision}`,
		current: { generation, token },
		children: { generation, token },
	},
	calls: false,
});

function phase(value: Followed | null): string | null {
	return value?.phase ?? null;
}

Deno.test("however many views want an object, one handle and one loop serve it", async () => {
	const { store, follows, asked } = harness();
	const gives = [store.want(wanted), store.want(wanted), store.want(wanted)];
	await settle();
	assertEquals(asked, [["transcript", wanted.link, "brief"]]);
	assertEquals([follows.length, follows[0]?.reads.length, store.resources], [1, 1, 1]);
	assertEquals(phase(store.read(wanted)), "asking");
	follows[0]?.answer(null);
	await settle();
	assertEquals(follows[0]?.reads.length, 1, "a read with nothing new is read again");
	follows[0]?.answer(copy("1"));
	await settle();
	assertEquals(store.read(wanted), reads("1"));
	gives[0]?.();
	gives[0]?.();
	gives[1]?.();
	assertEquals([follows[0]?.released, store.resources], [0, 1], "a wanter gives up once, and one still wants it");
	gives[2]?.();
	await settle();
	assertEquals([follows[0]?.released, follows[0]?.freed, store.resources], [1, 1, 0]);
	assertEquals(store.read(wanted), null);
});

Deno.test("an object under another is asked for once the session holds the whole copy it is asked through", async () => {
	const { store, follows, asked, replaceLink } = harness();
	const whole: Wanted = { ...wanted, depth: "whole" };
	const child: Wanted = { ...wanted, under: [{ number: 3, kind: "terminal" }] };
	const below = ["transcript", wanted.link, "brief", 3, "terminal"];
	const parentAt = (depth: string) => asked.findLastIndex((ask) => ask.length === 3 && ask[2] === depth);
	const gives = [store.want(wanted), store.want(child)];
	await settle();
	follows[0]?.answer(copy("1"));
	await settle();
	assertEquals(asked, [["transcript", wanted.link, "brief"]], "a brief copy is no way through");
	gives.push(store.want(whole));
	await settle();
	assertEquals(asked.length, 2, "the child waits for the whole copy");
	follows[parentAt("whole")]?.answer(copy("1"));
	await settle();
	assertEquals(asked.at(-1), below);
	// A new link asks the parent again, and the child waits for its new copy.
	replaceLink();
	store.relink();
	await settle();
	assertEquals(asked.length, 5);
	follows[parentAt("whole")]?.answer(stop("closed", "2"));
	await settle();
	assertEquals(asked.at(-1), below, "a stop the session keeps holds the copy to ask through");
	for (const give of gives) give();
});

Deno.test("a follow with no copy yet stays asking, and a read in flight at the last give-up reaches nothing", async () => {
	const { store, follows, runFrames } = harness();
	let heard = 0;
	store.subscribe(wanted, () => heard++);
	const give = store.want(wanted);
	await settle();
	follows[0]?.answer({ stopped: null, current: null, children: null, copy: null });
	await settle();
	assertEquals(phase(store.read(wanted)), "asking");
	give();
	follows[0]?.answer(copy("9"));
	await settle();
	runFrames();
	assertEquals([store.read(wanted), heard, follows[0]?.reads.length], [null, 0, 0]);
	const again = store.want(wanted);
	await settle();
	assertEquals([phase(store.read(wanted)), follows.length], ["asking", 2], "the same object is a new entry");
	again();
});

Deno.test("a handle that opens after the last wanter left is released and freed", async () => {
	const opening = Promise.withResolvers<void>();
	const { store, follows } = harness(() => opening.promise);
	const give = store.want(wanted);
	await settle();
	give();
	opening.resolve();
	await settle();
	assertEquals([follows[0]?.released, follows[0]?.freed, follows[0]?.reads.length, store.resources], [1, 1, 0, 0]);
});

Deno.test("a stop its session remembers ends the loop and stays for as long as the object is wanted", async () => {
	for (const word of ["closed", "gone"]) {
		const { store, follows } = harness();
		const give = store.want(wanted);
		await settle();
		follows[0]?.answer(copy("1"));
		await settle();
		follows[0]?.answer(stop(word, word === "gone" ? null : "2"));
		await settle();
		const value = store.read(wanted);
		assertEquals(value?.phase, "stopped");
		assert(value?.phase === "stopped" && value.stopped === word, "the stop word is kept");
		assertEquals(value.copy?.revision ?? null, word === "gone" ? null : "2", "the answer's own copy");
		assertEquals([follows[0]?.released, follows[0]?.freed, store.resources], [1, 1, 0]);
		store.retry(wanted);
		await settle();
		assertEquals(follows.length, 1, `${word} is not asked again`);
		give();
	}
});

Deno.test("any other stop shows the copy its session kept and waits for a retry", async () => {
	const stops: readonly (readonly [string, string | null])[] = [
		["unreachable", "1"],
		["refused", "1"],
		["opening", "1"],
		["undialed", "1"],
		["paused", "1"],
		["retired", null],
	];
	for (const [word, kept] of stops) {
		const { store, follows, laters } = harness();
		store.want(wanted);
		await settle();
		follows[0]?.answer(copy("1"));
		await settle();
		follows[0]?.answer(stop(word, kept));
		await settle();
		assertEquals(store.read(wanted), { phase: "stopped", stopped: word, copy: stoppedCopy(kept) });
		await new Promise((resume) => setTimeout(resume, 20));
		assertEquals(follows.length, 1, "nothing asks again before a retry or a wait");
		assertEquals(
			laters.length,
			["unreachable", "refused", "opening"].includes(word) ? 1 : 0,
			`${word}: only a stop that time may clear is asked about again on its own`,
		);
		store.retry(wanted);
		await settle();
		assertEquals(follows.length, 2);
		assertEquals(phase(store.read(wanted)), "stopped", "the stop shows while it asks");
		follows[1]?.answer(copy("2"));
		await settle();
		assertEquals(store.read(wanted), reads("2"));
		store.stop();
	}
});

Deno.test("a host that is not asked yet is asked again after the wait, and followed once it answers", async () => {
	const { store, follows, laters } = harness();
	store.want(wanted);
	await settle();
	follows[0]?.answer(stop("opening"));
	await settle();
	assertEquals(store.read(wanted), { phase: "stopped", stopped: "opening", copy: null });
	assertEquals([follows.length, laters.length, laters[0]?.ms], [1, 1, REACH_AGAIN_FIRST_MS]);
	laters[0]?.run();
	await settle();
	follows[1]?.answer(copy("1"));
	await settle();
	assertEquals(store.read(wanted), reads("1"));
	store.stop();
});

Deno.test("a host that could not be reached is asked again on its own, at a wait that doubles to a bound", async () => {
	const { store, follows, laters } = harness();
	const give = store.want(wanted);
	const waits: number[] = [];
	for (let at = 0; at < 7; at++) {
		await settle();
		follows[at]?.answer(stop("unreachable"));
		await settle();
		const later = laters[at];
		assert(later != null && !later.cancelled, "a wait is set");
		waits.push(later.ms);
		later.run();
	}
	assertEquals(waits, [1, 2, 4, 8, 16, 30, 30].map((s) => Math.min(s * REACH_AGAIN_FIRST_MS, REACH_AGAIN_MOST_MS)));
	await settle();
	follows[7]?.answer(copy("1"));
	await settle();
	follows[7]?.answer(stop("unreachable", "1"));
	await settle();
	assertEquals(laters.at(-1)?.ms, REACH_AGAIN_FIRST_MS, "a copy starts the wait over");
	assertEquals(store.read(wanted), { phase: "stopped", stopped: "unreachable", copy: stoppedCopy("1") });
	store.retry(wanted);
	await settle();
	assertEquals([laters.at(-1)?.cancelled, follows.length], [true, 9], "a retry asks at once and drops the wait");
	follows[8]?.answer(stop("unreachable"));
	await settle();
	give();
	assertEquals(laters.at(-1)?.cancelled, true, "an object nobody wants is not asked again");
	laters.at(-1)?.run();
	await settle();
	assertEquals(follows.length, 9);
	store.stop();
});

Deno.test("an answer the page cannot read, or a failure, is a refusal that waits for a retry", async () => {
	const { store, follows } = harness();
	store.want(wanted);
	await settle();
	follows[0]?.answer(stop("exploded"));
	await settle();
	assertEquals(phase(store.read(wanted)), "refused");
	assertEquals([follows[0]?.released, follows[0]?.freed], [1, 1]);
	store.retry(wanted);
	await settle();
	follows[1]?.fail(new Error("the session said no"));
	await settle();
	const value = store.read(wanted);
	assert(value?.phase === "refused" && value.reason !== "", "a refusal carries text");
	store.stop();
});

Deno.test("a refused hold is a refusal, and a retry asks again", async () => {
	let refuse = true;
	const follows: FakeFollow[] = [];
	const port = linkPort({
		current: () => ({
			generation: 0,
			workspace: fakeHandle<RoomsManagedWorkspace>({
				liveFollowing: () => {
					if (refuse) return Promise.reject(new Error("no hold"));
					const follow = new FakeFollow();
					follows.push(follow);
					return Promise.resolve(follow.handle);
				},
			}),
		}),
		lost() {},
		available: () => Promise.resolve(false),
		ready: () => Promise.resolve(),
	});
	const store = new ManagedFollowing(port, () => false, () => {});
	store.want(wanted);
	await settle();
	assertEquals(phase(store.read(wanted)), "refused");
	refuse = false;
	store.retry(wanted);
	await settle();
	assertEquals([phase(store.read(wanted)), follows.length], ["asking", 1]);
	store.stop();
});

Deno.test("a new link frees the old handles and asks again, keeping the copy in view", async () => {
	const { store, follows, replaceLink } = harness();
	store.want(wanted);
	await settle();
	follows[0]?.answer(copy("1"));
	await settle();
	replaceLink();
	store.relink();
	await settle();
	assertEquals([follows[0]?.released, follows[0]?.freed, follows.length], [0, 1, 2]);
	assertEquals(store.read(wanted), reads("1"));
	follows[0]?.answer(copy("old"));
	await settle();
	assertEquals(store.read(wanted), reads("1"));
	follows[1]?.answer(copy("2"));
	await settle();
	assertEquals(store.read(wanted), reads("2", 1));
	assertEquals(store.resources, 1);
	store.stop();
});

Deno.test("a new link revalidates a closed publication and asks a waiting one again", async () => {
	const { store, follows, replaceLink } = harness();
	const other: Wanted = { ...wanted, link: "ocapn://y.tcp-testing-only/s/two" };
	store.want(wanted);
	store.want(other);
	await settle();
	follows[0]?.answer(stop("closed", "5"));
	follows[1]?.answer(stop("unreachable"));
	await settle();
	replaceLink();
	store.relink();
	await settle();
	assertEquals(follows.length, 4, "both publications are asked over the new link");
	store.stop();
});

Deno.test("a handle that opens over a replaced link is freed without a release", async () => {
	const opening = Promise.withResolvers<void>();
	const { store, follows, replaceLink } = harness(() => opening.promise);
	store.want(wanted);
	await settle();
	replaceLink();
	opening.resolve();
	store.relink();
	await settle();
	assertEquals([follows[0]?.released, follows[0]?.freed], [0, 1]);
	store.stop();
});

Deno.test("subscribers hear each key once per frame, with the latest value", async () => {
	const { store, follows, frames, runFrames } = harness();
	const other: Wanted = { ...wanted, depth: "whole" };
	const heard: string[] = [];
	const unsubscribe = store.subscribe(wanted, () => heard.push(`brief ${phase(store.read(wanted))}`));
	store.subscribe(other, () => heard.push("whole"));
	store.want(wanted);
	await settle();
	follows[0]?.answer(copy("1"));
	await settle();
	follows[0]?.answer(copy("2"));
	await settle();
	assertEquals([heard, frames.length], [[], 1], "one frame is asked for, and nothing is told before it");
	runFrames();
	assertEquals(heard, ["brief following"]);
	assertEquals(store.read(wanted), reads("2"));
	unsubscribe();
	follows[0]?.answer(copy("3"));
	await settle();
	runFrames();
	assertEquals(heard.length, 1, "a view that left hears nothing");
	store.stop();
});

Deno.test("a call goes over the open hold, and a hold is asked for again when what the access may call changes", async () => {
	const { store, follows, access } = harness();
	const calls = () => {
		const value = store.read(wanted);
		return value?.phase === "following" ? value.calls : null;
	};
	const unheld: unknown = await store.call(wanted, null, 4, "stop", "").then(() => null, (error: unknown) => error);
	assert(LocalRefusal.is(unheld, "live-control-unheld"), "nothing is followed, so nothing is called");
	const give = store.want(wanted);
	await settle();
	follows[0]?.answer(copy("1"));
	await settle();
	assertEquals(
		[follows[0]?.calls, calls()],
		[false, false],
		"an access that may not call asks for a hold that reads",
	);
	store.admitted();
	await settle();
	assertEquals(follows.length, 1, "an access that may call what it could before keeps its holds");
	access.calls = true;
	store.admitted();
	await settle();
	assertEquals([follows.length, follows[0]?.released, follows[0]?.freed, follows[1]?.calls], [2, 1, 1, true]);
	assertEquals(calls(), false, "the copy kept in view calls nothing until the new hold answers");
	follows[1]?.answer(copy("1"));
	await settle();
	assertEquals(calls(), true);
	const displayed = store.read(wanted);
	assert(displayed?.phase === "following", "the view has an accepted display");
	assertEquals(await store.call(wanted, displayed.copy, 4, "stop", "now"), "done");
	assertEquals(follows[1]?.called, [[token, 4, "stop", "now"]]);
	access.calls = false;
	store.admitted();
	assertEquals(calls(), false, "an access that may no longer call is shown no control at once");
	give();
	await settle();
	store.stop();
});

Deno.test("a control gesture uses the stamp of the display that issued it", async () => {
	const { store, follows, access, replaceLink } = harness();
	access.calls = true;
	store.want(wanted);
	await settle();
	follows[0]?.answer(copy("1"));
	await settle();
	const displayed = store.read(wanted);
	assert(displayed?.phase === "following", "the view has an accepted display");
	follows[0]?.answer({ ...copy("2"), current: "0:0:2" });
	await settle();
	assertEquals(await store.call(wanted, displayed.copy, 4, "stop", ""), "done");
	assertEquals(follows[0]?.called, [[token, 4, "stop", ""]]);

	replaceLink();
	store.relink();
	await settle();
	follows[1]?.answer(copy("1"));
	await settle();
	const stale: unknown = await store.call(wanted, displayed.copy, 4, "stop", "").then(() => null, (error) => error);
	assert(LocalRefusal.is(stale, "live-control-unheld"), "the replacement link refuses the old display");
	assertEquals(follows[1]?.called, []);
	store.stop();
});

Deno.test("a child selected on one link is never selected from a replacement link", async () => {
	const { store, follows, asked, replaceLink } = harness();
	const parent: Wanted = { ...wanted, depth: "whole" };
	store.want(parent);
	await settle();
	follows[0]?.answer(copy("1"));
	await settle();
	const shown = store.read(parent);
	assert(shown?.phase === "following" && shown.copy.children != null, "the parent view issued a child stamp");
	const child: Wanted = { ...parent, under: [{ number: 3, kind: "terminal", selected: shown.copy.children }] };
	store.want(child);
	await settle();
	assertEquals(asked.length, 2);
	replaceLink();
	store.relink();
	await settle();
	follows[2]?.answer(copy("1"));
	await settle();
	assertEquals(asked.length, 3);
	assertEquals(store.read(child)?.phase, "refused");
	store.stop();
});

Deno.test("stopping frees every handle and answers nobody", async () => {
	const { store, follows, runFrames } = harness();
	let heard = 0;
	store.subscribe(wanted, () => heard++);
	store.want(wanted);
	await settle();
	follows[0]?.answer(copy("1"));
	await settle();
	store.stop();
	assertEquals([follows[0]?.released, follows[0]?.freed, store.resources], [0, 1, 0]);
	follows[0]?.reads.at(0)?.resolve(copy("2"));
	await settle();
	runFrames();
	assertEquals([heard, store.read(wanted)], [0, null]);
	store.want(wanted)();
	await settle();
	assertEquals(follows.length, 1, "a stopped store follows nothing");
});
