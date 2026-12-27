// An early WebRTC answer leaves the directory admission deadline in force.
import { type Behavior, type Ref, RemotePromise } from "@glowcap/runtime";
import { refFromId } from "../../../bindings/ts/runtime/value.ts";
import { within, withVirtualClock } from "../../../bindings/ts/test/channel_pair.ts";
import { DirectorySignaling } from "../lib/directory_signal.ts";
import { SIGNAL_EXCHANGE_TIMEOUT_MS } from "../lib/limits.ts";
import { SIG_ACCEPTED, SIG_ANSWER, SIG_CANDIDATE } from "../lib/protocol.ts";
import { assert, assertEquals } from "./assert.ts";

function exchange(admission = Promise.resolve(null)) {
	const candidates: string[] = [];
	const replies: Behavior[] = [];
	const released: Ref[] = [];
	const session = {
		spawn(behavior: Behavior) {
			replies.push(behavior);
			return refFromId(1n);
		},
		send: () => RemotePromise.local(() => admission),
		tell: () => Promise.resolve(),
		release: (capability: Ref) => released.push(capability),
	};
	const signaling = new DirectorySignaling(session, refFromId(2n), session.release, () => session);
	const stop = signaling.onSignalCandidate("peer", (ice) => candidates.push(ice));
	const reply = replies.at(0);
	assert(reply != null, "the signaling exchange did not mint a reply capability");
	return { signaling, reply, released, stop, candidates };
}

Deno.test("a signaling reply capability admits exact data and returns unexpected capabilities", () => {
	const { reply, released, stop } = exchange();
	const refused = (verb: string, args: Parameters<Behavior>[1]): boolean => {
		try {
			reply(verb, args);
			return false;
		} catch {
			return true;
		}
	};
	assertEquals(refused(SIG_ACCEPTED, ["exchange", "surplus"]), true);
	assertEquals(refused("unknown", []), true);
	const unexpected = refFromId(3n);
	assertEquals(refused("unknown", [unexpected]), true);
	assert(released.length === 1 && released[0] === unexpected, "release only the unexpected capability");
	stop();
});

Deno.test("closing the directory detaches the sink and takes sole ownership of its reply", () => {
	const { signaling, reply, released, stop, candidates } = exchange();
	reply(SIG_CANDIDATE, ["first"]);
	const replies = signaling.abandon("directory closed");
	reply(SIG_CANDIDATE, ["late"]);
	stop();
	assertEquals(replies.length, 1);
	assertEquals(candidates, ["first"]);
	assertEquals(released.length, 0);
	assertEquals(signaling.abandon("already closed").length, 0);
});

Deno.test("an early WebRTC answer waits for admission", async () => {
	const { signaling, reply, stop } = exchange();
	try {
		const answer = signaling.signalOffer("peer", "offer");
		reply(SIG_ANSWER, ["early"]);
		reply(SIG_ACCEPTED, ["exchange"]);
		assertEquals(await answer, "early");
	} finally {
		stop();
	}
});

Deno.test("stopping an answered offer still cancels pending directory admission", async () => {
	const admission = Promise.withResolvers<null>();
	const { signaling, reply, stop } = exchange(admission.promise);
	const answer = signaling.signalOffer("peer", "offer");
	reply(SIG_ACCEPTED, ["exchange"]);
	reply(SIG_ANSWER, ["early"]);
	stop();
	admission.resolve(null);
	const [result] = await Promise.allSettled([answer]);
	assert(result.status === "rejected", "the stopped exchange must not return a usable answer");
	assertEquals(result.reason.message, "rooms: signaling exchange stopped");
});

Deno.test("an early WebRTC answer cannot disarm the admission deadline", async () => {
	const { signaling, reply, stop } = exchange();
	try {
		const elapsed = await withVirtualClock(async () => {
			const answer = signaling.signalOffer("peer", "offer");
			reply(SIG_ANSWER, ["early"]);
			const candidate = signaling.signalCandidate("peer", "ice");
			const outcomes = await within(Promise.allSettled([answer, candidate]), 1000, "admission deadline");
			for (const result of outcomes) {
				assert(result.status === "rejected", "an exchange proceeded without admission");
				assert(result.reason instanceof Error, "expected a signaling refusal");
				assertEquals(result.reason.message, "rooms: signaling exchange timed out");
			}
		});
		assertEquals(elapsed, SIGNAL_EXCHANGE_TIMEOUT_MS);
	} finally {
		stop();
	}
});
