import { BINDING_BEHAVIOR_TASK_CAP, INTERNAL, WOULD_BLOCK } from "@glowcap/abi";
import { GlowcapError, VowBroken } from "../errors.ts";
import { Host } from "../host.ts";
import { Session } from "../session.ts";
import { type Argument, Forward, Ref } from "../value.ts";
import { assert, assertDeepEquals, assertEquals, assertRejects } from "../../test/assert.ts";
import { within } from "../../test/channel_pair.ts";
import { type Rig, withRig } from "../../test/ending_rig.ts";

/** A Host whose count of running told behaviors a test can set. */
class CountedHost extends Host {
	get toldRunning(): number {
		return this._toldRunning;
	}
	set toldRunning(count: number) {
		this._toldRunning = count;
	}
	turnLookups = 0;
	override turnSession(...args: Parameters<Host["turnSession"]>): Session | null {
		this.turnLookups++;
		return super.turnSession(...args);
	}
	readonly sentVerbs: (string | null)[] = [];
	override send(...call: Parameters<Host["send"]>): ReturnType<Host["send"]> {
		this.sentVerbs.push(call[1]);
		return super.send(...call);
	}
}

Deno.test("local sends break even when inspecting the thrown value would throw", async () => {
	await withRig(async ({ dialed }) => {
		const { proxy, revoke } = Proxy.revocable({}, {});
		revoke();
		const typed = new GlowcapError(INTERNAL, "typed");
		const actor = dialed.spawn((verb) => {
			if (verb === "proxy") throw proxy;
			if (verb === "typed") throw typed;
			return 7n;
		});
		const failure = await assertRejects(async () => await dialed.send(actor, "proxy"));
		assert(failure instanceof VowBroken);
		assertEquals(await assertRejects(async () => await dialed.send(actor, "typed")), typed);
		assertEquals(await dialed.send(actor, "again"), 7n);
	});
});

Deno.test("a tell past the running-behavior cap is refused before its behavior starts", async () => {
	const host = new CountedHost();
	// Stands in for all but one of a cap's worth of told behaviors still running.
	host.toldRunning = BINDING_BEHAVIOR_TASK_CAP - 1;
	try {
		const gate = Promise.withResolvers<void>();
		const started: (string | null)[] = [];
		const actor = host.spawn(async (verb) => {
			started.push(verb);
			if (verb === "wait") await gate.promise;
			if (verb === "fail") throw new Error("async sentinel");
			return 7n;
		});
		const proxy = host.spawn((_verb, args) => new Forward(actor, "forwarded", args));
		const thrower = host.spawn(() => {
			throw new Error("sync sentinel");
		});
		const sync = host.spawn((verb) => {
			started.push(verb);
			return null;
		});
		host.tell(actor, "wait");
		host.tell(actor, "refused");
		host.tell(sync, "refused sync");
		await host.kickActions();
		assertDeepEquals(started, ["wait"]);
		assertEquals(host.toldRunning, BINDING_BEHAVIOR_TASK_CAP);
		const failures = host.takeFailures();
		assert(
			failures.length === 2 &&
				failures.every((f) =>
					f.operation === "tell.behavior" && f.primaryResult === WOULD_BLOCK &&
					f.primaryMessage.includes("async behaviors are already running")
				),
			`the refused tells reported ${failures.map((f) => `${f.primaryResult}: ${f.primaryMessage}`).join()}`,
		);

		// An answered call has a caller to bound it, so the cap never refuses one.
		assertEquals(await host.send(actor, "answered"), 7n);
		assertEquals(await host.send(proxy, "any"), 7n);
		// The turn itself forwards, as it does below the cap. The Host sends nothing of its own.
		assertEquals(started.at(-1), "forwarded");
		assertDeepEquals(host.sentVerbs, ["answered", "any"]);
		await assertRejects(() => host.send(actor, "fail"), "async sentinel");
		await assertRejects(() => host.send(thrower, "any"), "sync sentinel");
		assertEquals(host.toldRunning, BINDING_BEHAVIOR_TASK_CAP);

		gate.resolve();
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(host.toldRunning, BINDING_BEHAVIOR_TASK_CAP - 1);
		host.tell(actor, "admitted");
		await host.kickActions();
		assertEquals(started.at(-1), "admitted");
	} finally {
		await host.close();
	}
});

// The peer handles this fetch after the tell, without entering another behavior.
async function afterTell(dialed: Session): Promise<void> {
	dialed.release(await within(dialed.fetch("service"), 2_000, "fetch after tell"));
}

Deno.test("a partner's tell past the running-behavior cap is recorded as would-block", async () => {
	const host = new CountedHost();
	await withRig(
		async ({ dialed, service }) => {
			host.toldRunning = BINDING_BEHAVIOR_TASK_CAP;
			const lookups = host.turnLookups;
			await dialed.tell(service, "note", []);
			await afterTell(dialed);
			assertEquals(host.turnLookups, lookups);
			host.toldRunning = 0;
			const records = host.takeFailures().map((f) => [f.operation, f.primaryResult, f.primaryMessage]);
			const refusal = new GlowcapError(
				WOULD_BLOCK,
				`${BINDING_BEHAVIOR_TASK_CAP} async behaviors are already running`,
			);
			assertDeepEquals(records, [["tell.behavior", WOULD_BLOCK, refusal.message]]);
		},
		undefined,
		undefined,
		host,
	);
});

Deno.test("a behavior runs as its Host's turn whichever verb runs it", async () => {
	// Each verb runs the queued tell before it returns, or leaves it to the next
	// drain. The behavior then tells and awaits as it would under any drain.
	const verbs: Record<string, (rig: Rig, far: Ref) => unknown> = {
		"the action drain": () => null,
		"Session.fetch": ({ accepted }) => accepted.fetch("inbox"),
		"Session.send": ({ accepted }, far) => accepted.send(far, "note", []),
		"Session.tell": ({ accepted }, far) => accepted.tell(far, "note", []),
		"Session.listen": ({ accepted }, far) => accepted.listen(far),
		"Host.send": ({ accepted }, far) => accepted.host.send(far, "note", []),
		"Host.tell": ({ accepted }, far) => accepted.host.tell(far, "note", []),
		"Session.breakFarPromises": ({ accepted }) => accepted.breakFarPromises("gone"),
		"Session.release": ({ accepted }, far) => {
			accepted.release(far);
			accepted.host.drainGc();
		},
		"Session.close": ({ accepted }) => accepted.close(),
	};
	for (const [verb, call] of Object.entries(verbs)) {
		await withRig(async (rig) => {
			const { host } = rig.accepted;
			rig.dialed.publish("inbox", () => null);
			const far = await rig.accepted.fetch("inbox");
			const heard = Promise.withResolvers<Argument>();
			const inbox = host.spawn((_verb, args) => {
				heard.resolve(args[0]);
				return null;
			});
			const relay = host.spawn((_verb, args) => {
				host.tell(inbox, "note", args);
				return Promise.resolve("relayed");
			});
			const relayed = host.send(relay, "relay", ["through"]);
			const called = Promise.allSettled([call(rig, far)]);
			assertEquals(await within(relayed, 2_000, `the async reply under ${verb}`), "relayed");
			assertEquals(await within(heard.promise, 2_000, `the tell under ${verb}`), "through");
			await called;
		});
	}
});

Deno.test("a told behavior that fails leaves one record", async () => {
	await withRig(async (rig) => {
		const { accepted, dialed } = rig;
		const { host } = accepted;
		const thrower = accepted.spawn(() => {
			throw new Error("it failed");
		});
		const rejecter = accepted.spawn(() => Promise.reject(new Error("it failed")));
		const forwarder = accepted.spawn(() => new Forward(thrower, "note", []));
		for (const [how, actor] of Object.entries({ thrower, rejecter, forwarder })) {
			host.publish(how, () => actor);
			const far = await dialed.send(await dialed.fetch(how), "get", []);
			assert(far instanceof Ref, `the ${how} did not cross`);
			const tells: Record<string, () => unknown> = {
				"Host.tell": () => host.tell(actor, "note", []),
				"a Session.tell in process": () => accepted.tell(actor, "note", []),
				"a partner's tell": () => dialed.tell(far, "note", []),
			};
			for (const [via, tell] of Object.entries(tells)) {
				await tell();
				await afterTell(dialed);
				const records = host.takeFailures().map((f) => `${f.operation}, ${f.layer}: ${f.primaryMessage}`);
				assertDeepEquals([how, via, records], [how, via, ["tell.behavior, application-observer: it failed"]]);
			}
		}
	});
});
