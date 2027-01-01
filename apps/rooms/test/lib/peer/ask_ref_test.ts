// The answer shape determines which capability occurrences a caller can keep.
import { type Argument, type Ref, RemotePromise, type Session } from "@glowcap/runtime";
import { withVirtualClock } from "../../../../../bindings/ts/test/channel_pair.ts";
import { refFromId } from "../../../../../bindings/ts/runtime/value.ts";
import { ask, askRef } from "../../../lib/peer/ask.ts";
import { errorMessage } from "../../../lib/error_message.ts";
import { Directory } from "../../../lib/peer/directory.ts";
import { DirectoryPeering, type DurableRoom } from "../../../lib/peer/peering.ts";
import { openManagedRoom } from "../../../lib/peer/managed_room.ts";
import { fetchBlob } from "../../support/archive/files.ts";
import { BLOB_CHUNK } from "../../../lib/generated/application_data.ts";
import { assert, assertEquals } from "../../support/assert.ts";

function peer(answer: Argument | Promise<Argument>) {
	const released: Ref[] = [];
	const session = {
		send: () => RemotePromise.local(() => Promise.resolve(answer)),
		release: (ref: Ref) => released.push(ref),
	};
	return { session, released };
}

async function refusal(work: () => Promise<unknown>): Promise<string> {
	try {
		await work();
	} catch (error) {
		return errorMessage(error);
	}
	return "";
}

Deno.test("askRef answers the reference, and refuses in the caller's sentence", async () => {
	const answered = refFromId(3n);
	assert(
		await askRef(peer(answered).session, refFromId(1n), "verb", [], "no answer", "wrong answer") === answered,
		"a reference answer was not returned as it came",
	);
	const stray = refFromId(9n);
	const { session, released } = peer(["text", [stray]]);
	assertEquals(
		await refusal(() => askRef(session, refFromId(1n), "verb", [], "no answer", "wrong answer")),
		"wrong answer",
	);
	assert(released.length === 1 && released[0] === stray, "the reference in the wrong answer was not released");
});

Deno.test("a lease answered as a list holding a reference releases that reference", async () => {
	const authority = refFromId(10n);
	const durable = refFromId(11n);
	const stray = refFromId(12n);
	const released: Ref[] = [];
	const destination = {
		fetch: () => Promise.resolve(authority),
		send: () => Promise.resolve([stray]),
		release: (ref: Ref) => released.push(ref),
	} as unknown as Session;
	const source = {
		session: {
			profile: { captpVersion: "v1_0", codec: "syrup", features: 0 },
			host: { enliven: () => Promise.resolve(durable) },
			release() {},
		},
	} as unknown as Directory;
	const room: DurableRoom = { reference: durable, link: () => Promise.resolve("ocapn://source.example/s/room") };
	const peering = await DirectoryPeering.fetch({ session: destination } as Directory, "swiss");
	const said = await refusal(() => peering.publish("late", room, source));
	assertEquals(said, "publishDurableRoom did not return a lease capability");
	assert(released.includes(stray), "the reference in the wrong lease answer was not released");
});

Deno.test("an introduction answered as a list holding a reference releases that reference", async () => {
	const inbox = refFromId(20n);
	const stray = refFromId(21n);
	const released: Ref[] = [];
	const session = {
		serve: () => Promise.resolve(),
		fetch: () => Promise.resolve(inbox),
		send: () => Promise.resolve([stray]),
		release: (ref: Ref) => released.push(ref),
		close: () => Promise.resolve(),
	} as unknown as Session;
	const directory = await Directory.connect("ocapn://fixture.tcp", () => Promise.resolve(session));
	const said = await refusal(() => directory.introduceVia("bob", "11111111-1111-4111-8111-111111111111"));
	assertEquals(said, 'introduce("bob") did not return a capability');
	assert(released.includes(stray), "the reference in the wrong introduction answer was not released");
});

Deno.test("only a live introduction claims its exporter session", async () => {
	const inbox = refFromId(22n);
	const lateShared = refFromId(23n);
	const timely = refFromId(24n);
	const root = refFromId(25n);
	const lateFresh = refFromId(26n);
	const slow = Promise.withResolvers<Ref>();
	const onTime = Promise.withResolvers<Ref>();
	const afterClose = Promise.withResolvers<Ref>();
	const lastStarted = Promise.withResolvers<void>();
	const answers = [slow.promise, onTime.promise, Promise.resolve(root), afterClose.promise];
	const claimed: Ref[] = [];
	const released: Ref[] = [];
	let rootCloses = 0;
	let exporterCloses = 0;
	const exporter = { close: () => exporterCloses++ };
	const session = {
		serve: () => Promise.resolve(),
		fetch: () => Promise.resolve(inbox),
		send: () => {
			if (answers.length === 1) lastStarted.resolve();
			return answers.shift();
		},
		host: {
			exporterFor: (ref: Ref) => {
				claimed.push(ref);
				return ref === root ? session : exporter;
			},
		},
		release: (ref: Ref) => released.push(ref),
		close: () => Promise.resolve(rootCloses++),
	} as unknown as Session;
	const directory = await Directory.connect("ocapn://fixture.tcp", () => Promise.resolve(session));
	const introduce = () => directory.introduceVia("bob", "11111111-1111-4111-8111-111111111111");
	await withVirtualClock(async () => {
		assert((await refusal(introduce)).includes("did not finish redeeming"), "the late claim did not expire");
	});
	const current = introduce();
	onTime.resolve(timely);
	slow.resolve(lateShared);
	assert((await current).via === (exporter as unknown as Session), "the live claim did not receive its exporter");
	assert((await introduce()).via === null, "a directory route was returned as a direct connection");
	assertEquals(rootCloses, 0);
	const cancelled = refusal(introduce);
	await lastStarted.promise;
	await directory.close();
	afterClose.resolve(lateFresh);
	assertEquals(await cancelled, "the directory connection ended");
	await new Promise((resolve) => setTimeout(resolve, 0));
	assert(claimed.length === 2 && claimed[0] === timely && claimed[1] === root, "a late answer claimed an exporter");
	assert(
		released.length === 3 && released[0] === lateShared && released[1] === inbox && released[2] === lateFresh,
		"the late replies and directory reference must each be released once",
	);
	assertEquals(rootCloses, 1);
	assertEquals(exporterCloses, 0);
});

Deno.test("a reference that answers after the deadline is released once", async () => {
	const late = refFromId(30n);
	const answer = Promise.withResolvers<Argument>();
	const { session, released } = peer(answer.promise);
	await withVirtualClock(async () => {
		const said = await refusal(() => askRef(session, refFromId(1n), "verb", [], "nobody answered", "wrong"));
		assertEquals(said, "nobody answered");
	});
	answer.resolve(late);
	await new Promise((resolve) => setTimeout(resolve, 0));
	assert(released.length === 1 && released[0] === late, "the late reference was not released exactly once");
});

Deno.test("a data reply returns every imported occurrence, even inside a list", async () => {
	const stray = refFromId(10n);
	const { session, released } = peer(["data", [stray, stray]]);
	const message = await refusal(() => ask(session, refFromId(1n), "list", [], "no answer"));
	assert(message !== "", "data-only request accepted authority");
	assert(released.length === 2 && released.every((ref) => ref === stray), "both occurrences must be released");
});

Deno.test("an incomplete managed room answer returns the room and any surplus authority", async () => {
	const room = refFromId(10n);
	const extra = refFromId(11n);
	const { session, released } = peer([room, [extra]]);
	const message = await refusal(() => openManagedRoom(session, refFromId(1n), "one"));
	assert(message.includes("bootstrap"), message);
	assert(released.length === 2 && released[0] === room && released[1] === extra, "incomplete handoff leaked");
});

Deno.test("whole-file reads reject a chunk larger than requested even if it fits the file", async () => {
	const size = BLOB_CHUNK + 1;
	const { session } = peer(new Uint8Array(size));
	const file = { size, blob: refFromId(3n), name: "test", mime: "text/plain", width: 0, height: 0 };
	const message = await refusal(() => fetchBlob(session, file));
	assert(message.includes(String(BLOB_CHUNK)), message || "read exceeded its bound");
});

Deno.test("a timed-out data request still returns nested authority", async () => {
	const late = refFromId(30n);
	const answer = Promise.withResolvers<Argument>();
	const { session, released } = peer(answer.promise);
	assertEquals(await refusal(() => ask(session, refFromId(1n), "list", [], "no answer", 0)), "no answer");
	const original = console.error;
	const diagnostics: string[] = [];
	try {
		console.error = (message) => diagnostics.push(String(message));
		session.release = (ref) => {
			released.push(ref);
			throw new Error("release refused");
		};
		answer.resolve([[late]]);
		await new Promise((resolve) => setTimeout(resolve, 0));
	} finally {
		console.error = original;
	}
	assert(diagnostics.length === 1 && diagnostics[0].includes("release refused"), "lost late release failure");
	assert(released.length === 1 && released[0] === late, "the late data answer leaked its capability");
});
