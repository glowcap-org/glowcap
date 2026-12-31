// A private room that was made, or may have been, is never asked for twice.
/// <reference lib="dom" />
import { assert, assertEquals } from "../../../support/assert.ts";
import { fixture } from "../../../support/session_acts.ts";
import { nameTaken, timedOutOutcome } from "../../../support/attached_link.ts";
import { viewer } from "../../../support/viewer.ts";
import { browserFailure } from "../../../support/browser_failure.ts";
import { ResultExpired, TerminalObservationError } from "../../../../web/ui/session/changes/operation.ts";
import { RoomsError, SESSION_REQUEST_TIMED_OUT, SESSION_UNREACHABLE } from "../../../../lib/error_codes.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import { roomMade, roomMayExist } from "../../../../lib/text/admission.ts";
const { policyForRoomPreset, privateRoomPolicy } = await import("../../../../web/ui/state/rooms/room_policy.ts");

for (const from of ["the sidebar", "the card"] as const) {
	Deno.test(`a private room made from ${from} that does not open is never made again`, async () => {
		const f = fixture();
		const { store } = f.tab;
		const session = f.session;
		store.set({ mobile: false, railOpen: true });
		let made = 0;
		session.requests.createRoom = () => Promise.resolve(`room-${++made}`);
		session.navigation.selectAfterCommit = () => Promise.reject(new LocalRefusal("busy"));
		try {
			let said: string;
			if (from === "the sidebar") {
				await f.acts.openManagedRoom(f.id, "plans", privateRoomPolicy());
				said = store.get().toasts.map((toast) => toast.text).join();
			} else {
				const asked = { room: "plans", address: "", policy: privateRoomPolicy() };
				const outcome = await f.acts.join(asked, { kind: "exact", name: "ada" });
				said = outcome.ok ? "" : outcome.text;
			}
			assertEquals([made, store.get().refusedJoins.size], [1, 0]);
			assert(said.includes(roomMade), said);
		} finally {
			await session.openings.close();
			f.close();
		}
	});
}
Deno.test("a connection lost before a private room is asked for does not say it may exist", async () => {
	await using f = fixture([], () => {
		throw new RoomsError(SESSION_UNREACHABLE, "the link ended");
	});
	let made = 0;
	f.session.requests.createRoom = () => Promise.resolve(`room-${++made}`);
	const asked = { room: "plans", address: "", policy: privateRoomPolicy() };
	const outcome = await f.acts.join(asked, { kind: "exact", name: "ada" });
	assertEquals([outcome.ok, made], [false, 0]);
	assert(!outcome.ok && outcome.text !== "" && !outcome.text.includes(roomMayExist), "the text names the loss");
});
const unconfirmed = {
	"its result expired": () => new ResultExpired(),
	"its receipt was lost": () => new LocalRefusal("receipt-lost"),
	"it stayed unconfirmed": () => new LocalRefusal("change-unconfirmed"),
	"nothing observed it end": () => new TerminalObservationError("observation ended"),
};
for (const [why, refusal] of Object.entries(unconfirmed)) {
	for (const from of ["the sidebar", "the card"] as const) {
		Deno.test(`a private room asked for from ${from} is not offered again when ${why}`, async () => {
			await using f = fixture();
			const { store } = f.tab;
			const { requests } = f.session;
			store.set({ mobile: false, railOpen: true });
			const waits = new RoomsError("rate-limited", "retry-after-ms=1; scope=join; owner=directory");
			requests.createRoom = () => Promise.reject(waits);
			if (from === "the sidebar") await f.acts.openManagedRoom(f.id, "plans", privateRoomPolicy());
			else {
				const asked = { room: "plans", address: "", policy: privateRoomPolicy() };
				await f.acts.join(asked, { kind: "exact", name: "ada" });
			}
			const [refused] = store.get().refusedJoins.values();
			assert(refused != null || from === "the sidebar", "the wait keeps the join");
			await new Promise((resolve) => setTimeout(resolve, 5));
			requests.createRoom = () => Promise.reject(refusal());
			if (refused != null) assertEquals(await f.acts.retryJoin(refused), false);
			else await f.acts.openManagedRoom(f.id, "plans", privateRoomPolicy());
			assertEquals(store.get().refusedJoins.size, 0);
			const [said] = store.get().toasts;
			assert(said.text.includes("plans"), said.text);
			const expired = why === "its result expired";
			assert(said.text.includes(expired ? roomMade : roomMayExist), said.text);
		});
	}
}
for (const from of ["the sidebar", "a kept policy", "the card"] as const) {
	Deno.test(`a public room asked for from ${from} is offered again when its answer was lost`, async () => {
		await using f = fixture();
		const { store } = f.tab;
		const { requests } = f.session;
		store.set({ mobile: false, railOpen: true });
		const policy = policyForRoomPreset("open");
		const ask = () =>
			from === "the sidebar"
				? f.acts.pickRoom(f.id, "garden")
				: from === "a kept policy"
				? f.acts.openManagedRoom(f.id, "garden", policy)
				: f.acts.join({ room: "garden", address: "", policy }, { kind: "exact", name: "ada" });
		requests.createRoom = () =>
			Promise.reject(new RoomsError("rate-limited", "retry-after-ms=1; scope=join; owner=directory"));
		await ask();
		const [refused] = store.get().refusedJoins.values();
		assert(refused != null, "the wait keeps the join");
		await new Promise((resolve) => setTimeout(resolve, 5));
		requests.createRoom = () => Promise.reject(new LocalRefusal("receipt-lost"));
		assertEquals(await f.acts.retryJoin(refused), false);
		assertEquals(store.get().refusedJoins.size, 1);
	});
}
for (const at of ["at once", "after its first answer was lost"] as const) {
	Deno.test(`a public room whose name is taken ${at} is said and not offered again`, async () => {
		await using f = fixture();
		const { store } = f.tab;
		const { requests } = f.session;
		store.set({ mobile: false, railOpen: true });
		const taken = () => Promise.reject(nameTaken("garden"));
		const policy = policyForRoomPreset("moderated");
		if (at === "at once") {
			requests.createRoom = taken;
			assertEquals(await f.acts.openManagedRoom(f.id, "garden", policy), false);
		} else {
			requests.createRoom = () => Promise.reject(new LocalRefusal("receipt-lost"));
			await f.acts.openManagedRoom(f.id, "garden", policy);
			const [refused] = store.get().refusedJoins.values();
			assert(refused != null, "a lost answer keeps the room to ask for again");
			requests.createRoom = taken;
			assertEquals(await f.acts.retryJoin(refused), false);
		}
		assertEquals([store.get().refusedJoins.size, store.get().toasts.length], [0, 1]);
	});
}
// The real creation over a workspace that misses its deadline while the link stands.
const missed = () => browserFailure(null, "no answer in time", SESSION_REQUEST_TIMED_OUT);
for (const at of ["before it was sent", "as it was sent", "once it was admitted"] as const) {
	const sent = at !== "before it was sent";
	Deno.test(`a private room whose request timed out ${at} is ${sent ? "not " : ""}offered again`, async () => {
		const f = fixture();
		const { store } = f.tab;
		const session = f.session;
		store.set({ mobile: false, railOpen: true });
		let submits = 0;
		const real = viewer({
			snapshot: () => Promise.resolve(f.current),
			prepareCommand: () =>
				sent
					? Promise.resolve({
						submit: () => {
							submits++;
							return Promise.resolve(at === "as it was sent" ? timedOutOutcome() : { status: "pending" });
						},
						status: () => Promise.reject(missed()),
						free() {},
					})
					: Promise.reject(missed()),
		});
		try {
			await real.readNow();
			session.requests.createRoom = (...asked) => real.requests.createRoom(...asked);
			await f.acts.openManagedRoom(f.id, "plans", privateRoomPolicy());
			assertEquals([submits, store.get().refusedJoins.size], sent ? [1, 0] : [0, 1]);
			const said = store.get().toasts.map((toast) => toast.text).join();
			assertEquals(said.includes(roomMayExist), sent, said);
		} finally {
			await session.openings.close();
			await real.close();
			f.close();
		}
	});
}
Deno.test("a private room given up on whose making is never confirmed is not offered again", async () => {
	const f = fixture();
	const { store } = f.tab;
	const session = f.session;
	store.set({ mobile: false, railOpen: true });
	session.requests.createRoom = () => Promise.reject(new Error("the route broke"));
	const making = Promise.withResolvers<string>();
	try {
		await f.acts.openManagedRoom(f.id, "plans", privateRoomPolicy());
		const [refused] = store.get().refusedJoins.values();
		assert(refused != null, "the private room is kept to retry");
		session.requests.createRoom = () => making.promise;
		const retried = f.acts.retryJoin(refused);
		await new Promise((resolve) => setTimeout(resolve, 1));
		session.openings.dismiss();
		assertEquals(await retried, false);
		assertEquals(store.get().refusedJoins.size, 1, "giving up alone keeps it");
		making.reject(new LocalRefusal("receipt-lost"));
		await session.openings.close();
		assertEquals(store.get().refusedJoins.size, 0);
		const said = store.get().toasts.map((toast) => toast.text).join();
		assert(said.includes("plans") && said.includes(roomMayExist), said);
	} finally {
		await session.openings.close();
		f.close();
	}
});

for (const from of ["the sidebar", "the card"] as const) {
	Deno.test(`a room this session already holds opens from ${from} during its directory's wait`, async () => {
		await using f = fixture();
		const { store } = f.tab;
		const waits = new RoomsError("rate-limited", "retry-after-ms=60000; scope=join; owner=directory");
		f.session.requests.createRoom = () => Promise.reject(waits);
		const open = async (name: string) => {
			if (from === "the sidebar") return await f.acts.pickRoom(f.id, name);
			const asked = { room: name, address: "", policy: privateRoomPolicy() };
			return (await f.acts.join(asked, { kind: "exact", name: "ada" })).ok;
		};
		assertEquals(await open("garden"), false);
		f.current.intent.conversations.push({
			kind: "room",
			id: "held",
			directory: f.id,
			name: "plans",
			access: "entrance",
			seat: "seat",
			control: null,
			reconnect: "manual",
			standing: null,
			draft: "",
		});
		assertEquals(await open("plans"), true);
		assertEquals(f.calls.filter(([verb]) => verb === "select"), [["select", ["held"]]]);
		assertEquals(await open("orchard"), false, "the wait still holds other rooms");
		assertEquals(store.get().actionRefusals.size > 0, true);
	});
}
