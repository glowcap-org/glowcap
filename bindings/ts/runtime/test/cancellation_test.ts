import { CLOSED, INTERNAL } from "@glowcap/abi";
import { takeRuntimeFailures } from "../context.ts";
import { GlowcapError } from "../errors.ts";
import { abortable, cancellationError } from "../internal/cancellation.ts";
import { assert, assertEquals } from "../../test/assert.ts";

Deno.test("abortable reports an asynchronous late-owner refusal exactly once", async () => {
	const controller = new AbortController();
	controller.abort();
	const { promise: pending, resolve: publish } = Promise.withResolvers<object>();
	const cleanupFailure = new Error("late close refused");
	const observed: unknown[] = [];

	await abortable(
		pending,
		controller.signal,
		(error) => observed.push(error),
		() => Promise.reject(cleanupFailure),
	).then(
		() => {
			throw new Error("cancelled operation resolved");
		},
		() => {},
	);
	publish({});
	await new Promise((resolve) => setTimeout(resolve, 0));
	assertEquals(observed.length, 1);
	assertEquals(observed[0], cleanupFailure);
});

Deno.test("abortable preserves cleanup and diagnostic-observer failures in the process seam", async () => {
	takeRuntimeFailures();
	const controller = new AbortController();
	controller.abort();
	const { promise: pending, resolve: publish } = Promise.withResolvers<object>();
	const cleanupFailure = new Error("late close refused");
	const observerFailure = new Error("observer refused");

	await abortable(
		pending,
		controller.signal,
		() => {
			throw observerFailure;
		},
		() => {
			throw cleanupFailure;
		},
	).catch(() => {});
	publish({});
	await new Promise((resolve) => setTimeout(resolve, 0));
	const failures = takeRuntimeFailures();
	assertEquals(failures.length, 2);
	assertEquals(failures[0].operation, "abortable.late-cleanup.diagnostic");
	assertEquals(failures[0].primaryResult, INTERNAL);
	assertEquals(failures[0].primaryMessage, cleanupFailure.message);
	assertEquals(failures[1].operation, "abortable.late-cleanup.diagnostic-observer");
	assertEquals(failures[1].primaryMessage, observerFailure.message);
});

Deno.test("abortable reports an uncancellable operation's late rejection", async () => {
	const controller = new AbortController();
	controller.abort();
	const { promise: pending, reject: refuse } = Promise.withResolvers<never>();
	const lateFailure = new Error("late dial refusal");
	const observed: unknown[] = [];

	await abortable(pending, controller.signal, (error) => observed.push(error)).catch(() => {});
	refuse(lateFailure);
	await new Promise((resolve) => setTimeout(resolve, 0));
	assertEquals(observed.length, 1);
	assertEquals(observed[0], lateFailure);
});

Deno.test("an unreadable abort reason still settles the cancellation", () => {
	const { proxy, revoke } = Proxy.revocable({}, {});
	revoke();
	const unreadable = Object.defineProperty(new Error(), "name", {
		get() {
			throw new Error("unreadable");
		},
	});
	for (const reason of [proxy, unreadable]) {
		const error = cancellationError(AbortSignal.abort(reason));
		assert(error instanceof GlowcapError && error.code === CLOSED);
	}
});
