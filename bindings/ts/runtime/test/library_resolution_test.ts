// What library resolution settles for reaches the failure journal and the
// load that follows.

import { secondaryFailures } from "../cleanup.ts";
import { takeRuntimeFailures } from "../failure_journal.ts";
import * as path from "node:path";
import { bareNameRefused, findDevRoot, isCompleteCachePath } from "../internal/ffi/load.ts";
import {
	archiveLoader,
	ensureRuntimeReady,
	ffi,
	injected_adapter_key,
	injectedAdapter,
} from "../internal/ffi/runtime.ts";
import { noteResolution, resolveNoting } from "../internal/ffi/resolution_notes.ts";
import { assert, assertEquals, rejects } from "../../test/assert.ts";
import contract from "../internal/ffi/c-abi-resolve.json" with { type: "json" };
import cases from "../../../../tools/c-abi/c-abi-resolve-cases.json" with { type: "json" };

Deno.test("a late adapter cannot reroute library resolution after the first FFI call", async () => {
	const host = await ensureRuntimeReady();
	ffi.libSuffix();
	Reflect.set(globalThis, injected_adapter_key, { ...host });
	try {
		assert(await ensureRuntimeReady() === host, "keep the active FFI adapter");
		assertEquals(injectedAdapter(), undefined);
	} finally {
		Reflect.deleteProperty(globalThis, injected_adapter_key);
	}
});

/** A path no library is at: its directory does not exist. */
const missing = () => `/glowcap-absent-${crypto.randomUUID()}/libglowcap_absent.so`;

Deno.test("a stale archive stays refused on retry until a matching library opens", () => {
	const original = ffi.dlopen;
	let attempts = 0;
	const closed: number[] = [];
	const cleanup = new Error("close failed");
	try {
		ffi.dlopen = () => {
			const attempt = ++attempts;
			return {
				bind() {
					if (attempt === 1) throw new Error("could not bind");
					return { fingerprint: () => attempt < 4 ? 1n : 2n };
				},
				close() {
					closed.push(attempt);
					if (attempt === 2) throw cleanup;
				},
			};
		};
		const open = archiveLoader(() => "test", { fingerprint: { parameters: [], result: "u64" } }, {
			symbol: "fingerprint",
			expected: 2n,
			archive: "test",
		});
		rejects(open, "could not bind");
		const mismatch = rejects(open, "callable surface does not match");
		assert(secondaryFailures(mismatch)[0] === cleanup, "lost the failed close");
		rejects(open, "callable surface does not match");
		assertEquals(open().fingerprint(), 2n);
		assert(open() === open(), "a verified archive was reopened");
		assertEquals(attempts, 4);
		assertEquals(closed.join(","), "1,2,3");
	} finally {
		ffi.dlopen = original;
	}
});

Deno.test("ambient cache paths are independent of the current drive and working directory", () => {
	for (const value of ["", "cache", "/cache", "\\cache", "C:", "C:cache", "\\\\server"]) {
		assert(!isCompleteCachePath(value, path.win32), JSON.stringify(value));
	}
	for (const value of ["C:\\cache", "C:/cache", "\\\\server\\share\\cache"]) {
		assert(isCompleteCachePath(value, path.win32), JSON.stringify(value));
	}
	assertEquals(isCompleteCachePath("/cache", path.posix), true);
	assertEquals(isCompleteCachePath("cache", path.posix), false);
});

// The cases every binding's resolver answers alike.
Deno.test("a module is in a checkout only at its own position in one", () => {
	const here = import.meta.dirname;
	assert(here != null, "this test runs from a file");
	const checkout = path.resolve(here, "../../../..");
	assertEquals(findDevRoot(), checkout);
	const siblings = Object.entries(contract.package_copies)
		.filter(([binding]) => binding !== "ts")
		.map(([, copy]) => path.dirname(copy));
	for (const { id, package: location, checkout: found } of cases.checkout_cases) {
		for (const sibling of location.includes("{sibling}") ? siblings : [""]) {
			const position = location.replace("{position}", "bindings/ts/runtime/internal/ffi").replace(
				"{sibling}",
				sibling,
			);
			const outcome = findDevRoot(path.join(checkout, position));
			assertEquals(`${id} ${sibling}: ${outcome}`, `${id} ${sibling}: ${found ? checkout : null}`);
		}
	}
});

Deno.test("a resolution note is a library-resolution event", () => {
	takeRuntimeFailures();
	resolveNoting(() => {
		noteResolution("download failed: https://example.invalid/x.tar.gz (soft-fail)");
		return missing();
	});
	const events = takeRuntimeFailures();
	assertEquals(events.length, 1);
	assertEquals(events[0].layer, "binding");
	assertEquals(events[0].operation, "library-resolution");
	assertEquals(events[0].primaryMessage, "download failed: https://example.invalid/x.tar.gz (soft-fail)");
});

Deno.test("a load that fails names what its resolution noted, with the open's error as cause", () => {
	const path = resolveNoting(() => {
		noteResolution("loading bare libglowcap_absent.so via the OS search path");
		return missing();
	});
	takeRuntimeFailures();
	let thrown: unknown = null;
	try {
		ffi.dlopen(path, {});
	} catch (error) {
		thrown = error;
	}
	assert(thrown instanceof Error, "the missing library loaded");
	assert(thrown.message.includes("loading bare libglowcap_absent.so via the OS search path"), thrown.message);
	assert(thrown.cause instanceof Error, "the open's own error was dropped");
});

Deno.test("a clean resolution of the same path leaves its load error as it was", () => {
	const path = missing();
	resolveNoting(() => {
		noteResolution("timed out waiting for cache lock (soft-fail)");
		return path;
	});
	resolveNoting(() => path);
	takeRuntimeFailures();
	let thrown: unknown = null;
	try {
		ffi.dlopen(path, {});
	} catch (error) {
		thrown = error;
	}
	assert(thrown instanceof Error, "the missing library loaded");
	assert(!thrown.message.includes("library resolution noted"), "a stale note reached a clean resolution's load");
});

Deno.test("a bare library name is refused where the loader searches the working directory", () => {
	for (const { os, refused } of cases.bare_name_cases) {
		assert(bareNameRefused(os) === refused, `${os} was ${refused ? "admitted" : "refused"}`);
	}
});
