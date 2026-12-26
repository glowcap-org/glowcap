import {
	consumedReleaseFailure,
	FfiHandle,
	FfiParent,
	type FfiRetirement,
	MAX_WAITING_OPERATIONS,
	SingleFlight,
} from "../transport/ffi_handle.ts";
import { assertDeepEquals, assertRejects } from "../../test/assert.ts";

class TestChild {
	readonly ffi: FfiHandle;
	readonly admitted: boolean;

	constructor(
		parent: FfiParent<TestChild>,
		shutdown: () => void,
		release: () => void | Promise<void>,
	) {
		this.ffi = new FfiHandle(
			"child",
			2n,
			shutdown,
			release,
			(retirement: FfiRetirement) => parent.retire(this, retirement),
		);
		this.admitted = parent.adopt(this);
	}

	close(): void {
		this.ffi.close();
	}
}

Deno.test("SingleFlight refuses concurrent FFI operations without retaining them", async () => {
	const { promise: blocked, resolve: finish } = Promise.withResolvers<void>();
	const gate = new SingleFlight("test read");
	const first = gate.run(() => blocked);
	assertDeepEquals(
		await assertRejects(() => gate.run(() => Promise.resolve())),
		new Error("test read already has an operation in flight"),
	);
	finish();
	await first;
	await gate.run(() => Promise.resolve());
});

Deno.test("SingleFlight refuses the wait past the process limit and admits it once one returns", async () => {
	const { promise: blocked, resolve: finish } = Promise.withResolvers<void>();
	const { promise: firstBlocked, resolve: finishFirst } = Promise.withResolvers<void>();
	const waiting = Array.from(
		{ length: MAX_WAITING_OPERATIONS },
		(_, index) => new SingleFlight(`read ${index}`).run(() => index === 0 ? firstBlocked : blocked),
	);
	const extra = new SingleFlight("extra read");
	assertDeepEquals(
		await assertRejects(() => extra.run(() => Promise.resolve())),
		new Error(
			"extra read refused: 24 transport reads and accepts are already waiting, the limit for one process",
		),
	);
	finishFirst();
	await waiting[0];
	await extra.run(() => Promise.resolve());
	finish();
	await Promise.all(waiting);
});

Deno.test("FfiHandle waits for leases before releasing", async () => {
	const { promise: useFinished, resolve: finishUse } = Promise.withResolvers<void>();
	const events: string[] = [];
	const handle = new FfiHandle(
		"test",
		1n,
		() => events.push("shutdown"),
		() => {
			events.push("release");
		},
		() => events.push("released"),
	);

	const using = handle.use(async () => await useFinished);
	handle.close();
	assertDeepEquals(events, ["shutdown"]);
	finishUse();
	await using;
	await handle.waitClosed();
	assertDeepEquals(events, ["shutdown", "release", "released"]);
});

Deno.test("FfiHandle exposes asynchronous release completion", async () => {
	const { promise: releaseFinished, resolve: finishRelease } = Promise.withResolvers<void>();
	const events: string[] = [];
	const handle = new FfiHandle(
		"test",
		1n,
		() => events.push("shutdown"),
		() => {
			events.push("release");
			return releaseFinished;
		},
		() => events.push("released"),
	);

	handle.close();
	assertDeepEquals(events, ["shutdown", "release"]);
	finishRelease();
	await handle.waitClosed();
	assertDeepEquals(events, ["shutdown", "release", "released"]);
});

Deno.test("FfiHandle continues release after shutdown throws", async () => {
	const failure = new Error("shutdown failed");
	const events: string[] = [];
	const retirements: FfiRetirement[] = [];
	const handle = new FfiHandle(
		"test",
		1n,
		() => {
			events.push("shutdown");
			throw failure;
		},
		() => {
			events.push("release");
		},
		(retirement) => retirements.push(retirement),
	);

	assertDeepEquals(await assertRejects(() => handle.waitClosed()), failure);
	assertDeepEquals(events, ["shutdown", "release"]);
	assertDeepEquals(retirements, [{ released: true, outcome: { ok: false, error: failure } }]);
});

Deno.test("FfiHandle reports failed release to its owner", async () => {
	const failure = new Error("release failed");
	const retirements: FfiRetirement[] = [];
	const handle = new FfiHandle(
		"test",
		1n,
		undefined,
		() => Promise.reject(failure),
		(retirement) => retirements.push(retirement),
	);

	assertDeepEquals(await assertRejects(() => handle.waitClosed()), failure);
	assertDeepEquals(retirements, [{ released: false, outcome: { ok: false, error: failure } }]);
});

Deno.test("FfiHandle distinguishes consumed release failures", async () => {
	const failure = new Error("released with cleanup failure");
	const retirements: FfiRetirement[] = [];
	const handle = new FfiHandle(
		"test",
		1n,
		undefined,
		() => Promise.resolve().then(() => consumedReleaseFailure(failure)),
		(retirement) => retirements.push(retirement),
	);

	assertDeepEquals(await assertRejects(() => handle.waitClosed()), failure);
	assertDeepEquals(retirements, [{ released: true, outcome: { ok: false, error: failure } }]);
});

Deno.test("FfiParent retains a child only once", async () => {
	const events: string[] = [];
	const parent = new FfiParent<TestChild>("parent", 1n, undefined, () => {
		events.push("parent");
	});
	const child = new TestChild(parent, () => {}, () => {
		events.push("child");
	});
	assertDeepEquals(parent.adopt(child), true);
	await parent.waitClosed();
	assertDeepEquals(events, ["child", "parent"]);
});

Deno.test("FfiParent joins siblings and pins the backend if a child throws before retirement", async () => {
	const failure = new Error("child interrupted");
	const events: string[] = [];
	const parent = new FfiParent<{ close(): void }>("parent", 1n, () => events.push("shutdown"), () => {
		events.push("released");
	});
	parent.adopt({
		close() {
			throw failure;
		},
	});
	parent.adopt({
		close() {
			events.push("sibling");
		},
	});
	assertDeepEquals(await assertRejects(() => parent.waitClosed()), failure);
	assertDeepEquals(events, ["sibling", "shutdown"]);
});

Deno.test("FfiParent retains a rejected late child through release", async () => {
	const { promise: construct, resolve: constructChild } = Promise.withResolvers<void>();
	const { promise: childRelease, resolve: finishChildRelease } = Promise.withResolvers<void>();
	const events: string[] = [];
	const parent = new FfiParent<TestChild>(
		"parent",
		1n,
		() => events.push("parent shutdown"),
		() => {
			events.push("parent release");
		},
	);

	let child!: TestChild;
	const operation = parent.use(async () => {
		await construct;
		child = new TestChild(
			parent,
			() => events.push("child shutdown"),
			() => {
				events.push("child release");
				return childRelease;
			},
		);
	});
	parent.close();
	constructChild();
	await operation;
	assertDeepEquals(child.admitted, false);
	assertDeepEquals(events, ["parent shutdown", "child shutdown", "child release"]);

	finishChildRelease();
	await parent.waitClosed();
	assertDeepEquals(events, [
		"parent shutdown",
		"child shutdown",
		"child release",
		"parent release",
	]);
});

Deno.test("FfiParent pins its backend when child release fails", async () => {
	const failure = new Error("child release failed");
	const events: string[] = [];
	const parent = new FfiParent<TestChild>(
		"parent",
		1n,
		() => events.push("parent shutdown"),
		() => {
			events.push("parent release");
		},
	);
	const child = new TestChild(
		parent,
		() => events.push("child shutdown"),
		() => Promise.reject(failure),
	);
	assertDeepEquals(child.admitted, true);

	assertDeepEquals(await assertRejects(() => parent.waitClosed()), failure);
	assertDeepEquals(events, ["child shutdown", "parent shutdown"]);
});

Deno.test("FfiParent retires a child whose failed release consumed it", async () => {
	const failure = new Error("child cleanup failed after release");
	const events: string[] = [];
	const parent = new FfiParent<TestChild>(
		"parent",
		1n,
		() => events.push("parent shutdown"),
		() => {
			events.push("parent release");
		},
	);
	const child = new TestChild(
		parent,
		() => events.push("child shutdown"),
		() => Promise.resolve().then(() => consumedReleaseFailure(failure)),
	);
	assertDeepEquals(child.admitted, true);

	assertDeepEquals(await assertRejects(() => parent.waitClosed()), failure);
	assertDeepEquals(events, ["child shutdown", "parent shutdown", "parent release"]);
});
