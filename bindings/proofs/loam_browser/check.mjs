// Real Chromium executes the linked consumer; each page wait has a deadline.
import assert from "node:assert/strict";
import process from "node:process";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { once } from "node:events";
import { chromium } from "playwright";

// Opt in after building the proof. Keep clocks and instrumentation out of CI.
const args = process.argv.slice(2);
const measure = args.length === 1 && args[0] === "--measure";
if (args.length && !measure) throw new Error("expected no arguments or --measure");
const root = new URL("../../../zig-out/wasm/loam-browser/", import.meta.url);
const server = createServer(async (request, response) => {
	try {
		const path = new URL(request.url, "http://localhost").pathname;
		if (path === "/") {
			response.writeHead(200, { "Content-Type": "text/html" });
			response.end("<!doctype html><title>Loam browser contract</title>");
			return;
		}
		const target = new URL(`.${path}`, root);
		if (!target.href.startsWith(root.href)) throw new Error("asset path escaped the proof build");
		const bytes = await readFile(target);
		response.writeHead(200, { "Content-Type": path.endsWith(".wasm") ? "application/wasm" : "text/javascript" });
		response.end(bytes);
	} catch {
		response.writeHead(404);
		response.end();
	}
});
server.listen(0, "127.0.0.1");
await once(server, "listening");
const browser = await chromium.launch({ headless: true });
try {
	const page = await browser.newPage();
	page.on("pageerror", (error) => console.error(error));
	page.on("console", (event) => {
		if (event.type() === "error") console.error(event.text());
	});
	const url = `http://127.0.0.1:${server.address().port}/`;
	const initialize = async () => {
		await page.goto(url);
		await page.evaluate(async () => {
			const binding = await import("/loam_browser_proof.js");
			await binding.default();
			globalThis.binding = binding;
			globalThis.refuseLoamWrite = (name = "glowcap-loam-browser-proof", at = 3) => {
				const original = IDBObjectStore.prototype.put;
				let writes = 0;
				IDBObjectStore.prototype.put = function (...args) {
					if (this.transaction.db.name === name && ++writes === at) {
						IDBObjectStore.prototype.put = original;
						throw new DOMException("injected mutation quota refusal", "QuotaExceededError");
					}
					return original.apply(this, args);
				};
			};
			globalThis.blockLoamStorage = (observeRestore) =>
				new Promise((resolve, reject) => {
					const opening = indexedDB.open("glowcap-loam-browser-proof", 1);
					opening.onerror = () => reject(opening.error);
					opening.onsuccess = () => {
						const database = opening.result;
						const transaction = database.transaction("rows", "readwrite");
						const rows = transaction.objectStore("rows");
						const originalGet = IDBObjectStore.prototype.get;
						let queued;
						const restoreQueued = new Promise((resolve) => {
							queued = resolve;
						});
						globalThis.waitLoamRestoreQueued = () => restoreQueued;
						let retired;
						const restoreRetired = new Promise((resolve) => {
							retired = resolve;
						});
						globalThis.waitLoamRestoreRetired = () => restoreRetired;
						const restores = new Set();
						const observedGet = function (...args) {
							const result = originalGet.apply(this, args);
							if (
								this.transaction.db.name === "glowcap-loam-browser-proof" &&
								this.transaction.mode === "readonly"
							) {
								if (!restores.has(this.transaction)) {
									restores.add(this.transaction);
									if (restores.size === 1) queued();
									else {
										IDBObjectStore.prototype.get = originalGet;
										this.transaction.addEventListener("complete", retired, { once: true });
									}
								}
							}
							return result;
						};
						if (observeRestore) IDBObjectStore.prototype.get = observedGet;
						let held = true;
						let answered = false;
						const timer = setTimeout(() => {
							held = false;
							transaction.abort();
							reject(new Error("storage blocker timed out"));
						}, 3000);
						globalThis.unblockLoamStorage = () => {
							held = false;
						};
						const next = () => {
							const request = rows.get(Uint8Array.of(109));
							request.onsuccess = () => {
								if (!answered) {
									answered = true;
									resolve();
								}
								if (held) next();
							};
						};
						transaction.oncomplete = transaction.onabort = (event) => {
							if (event.type === "abort" && IDBObjectStore.prototype.get === observedGet) {
								IDBObjectStore.prototype.get = originalGet;
							}
							clearTimeout(timer);
							database.close();
						};
						next();
					};
				});
		});
	};
	const bounded = async (operation) => {
		let timer;
		try {
			return await Promise.race([
				operation(),
				new Promise((_, reject) => {
					timer = setTimeout(() => reject(new Error("Loam browser contract timed out")), 10000);
				}),
			]);
		} finally {
			clearTimeout(timer);
		}
	};
	await initialize();
	const saved = await bounded(() => page.evaluate(() => binding.create()));
	console.log(JSON.stringify(JSON.parse(saved).costs));
	await initialize();
	await bounded(() => page.evaluate((saved) => binding.reopen(saved), saved));
	await bounded(() => page.evaluate((saved) => binding.cancelled_restore(saved), saved));
	await bounded(() => page.evaluate((saved) => binding.cancelled_call_progress(saved), saved));
	await bounded(() => page.evaluate((saved) => binding.buffered_restore(saved), saved));
	await bounded(() => page.evaluate((saved) => binding.retired_executor(saved), saved));
	await bounded(() => page.evaluate((saved) => binding.partial_restore(saved), saved));
	await initialize();
	const { result, samples } = await bounded(() =>
		page.evaluate(measure ? measureStorage : async (saved) => ({ result: await binding.operations(saved) }), saved)
	);
	const operations = JSON.parse(result);
	const byName = Object.fromEntries(operations.map((operation) => [operation.operation, operation]));
	for (const operation of operations) {
		console.log(
			`operation ${operation.operation}: transactions=${operation.transactions} js_calls=${operation.js_calls} callbacks=${operation.callbacks} planning_passes=${operation.planning_passes} rows_read=${operation.database_rows} writes_emitted=${operation.emitted_writes} copied_bytes=${operation.copied_bytes}`,
		);
	}
	for (const operation of operations) {
		// Structurally fixed: each transaction makes one js_execute call and each
		// emitted write makes one js_put call. Nothing else crosses from Rust.
		assert.equal(
			operation.js_calls,
			operation.transactions + operation.emitted_writes,
			`${operation.operation}: JavaScript calls are transactions plus writes`,
		);
		// A lower bound only: a transaction that began before the measured window
		// may settle inside it. Each planning pass enters Rust once.
		assert.ok(
			operation.callbacks >= operation.planning_passes,
			`${operation.operation}: each planning pass enters Rust once`,
		);
	}
	assert.ok(byName["cold read"].transactions >= 1, "a cold read reaches IndexedDB");
	assert.ok(byName["cold read"].database_rows > 0, "a cold read loads rows");
	// Warm reads and receipt replays answer from resident state and retained
	// receipts, so no part of the adapter runs.
	for (const resident of [byName["warm read"], byName["receipt replay"]]) {
		for (
			const field of ["transactions", "js_calls", "callbacks", "database_rows", "emitted_writes", "copied_bytes"]
		) {
			assert.equal(resident[field], 0, `${resident.operation} leaves ${field} at zero`);
		}
	}
	assert.equal(byName["closed receiver"].emitted_writes, 0, "closed receivers stay closed on retry");
	for (const write of [byName.edit, byName.share, byName["observe and poll"], byName.cancel]) {
		assert.ok(write.transactions >= 1, `${write.operation} commits through IndexedDB`);
		assert.ok(write.emitted_writes > 0, `${write.operation} emits writes`);
	}
	await bounded(() => page.evaluate(() => binding.cancelled_creation()));
	await bounded(() => page.evaluate(() => binding.record_bound()));
	await bounded(() => page.evaluate(() => binding.empty_store()));
	await bounded(() => page.evaluate(() => binding.deletion()));
	await bounded(() =>
		page.evaluate(async () => {
			refuseLoamWrite("glowcap-loam-size-proof", 1);
			const started = Promise.withResolvers();
			const resume = Promise.withResolvers();
			const storage = navigator.storage;
			const estimate = storage.estimate.bind(storage);
			try {
				await binding.size(() => {
					storage.estimate = async () => {
						started.resolve();
						await resume.promise;
						return estimate();
					};
					return started.promise;
				}, resume.resolve);
			} finally {
				resume.resolve();
				delete storage.estimate;
			}
		})
	);
	console.log(await bounded(() => page.evaluate(() => binding.collection())));
	const counts = await bounded(() =>
		page.evaluate(async () => {
			const count = () =>
				new Promise((resolve, reject) => {
					const request = indexedDB.open("glowcap-loam-abort-proof", 1);
					request.onerror = () => reject(request.error);
					request.onsuccess = () => {
						const database = request.result;
						const transaction = database.transaction("rows", "readonly");
						const result = transaction.objectStore("rows").count();
						transaction.oncomplete = () => {
							database.close();
							resolve(result.result);
						};
						transaction.onabort = () => {
							database.close();
							reject(transaction.error);
						};
					};
				});
			const before = await count();
			const original = IDBObjectStore.prototype.put;
			let writes = 0;
			IDBObjectStore.prototype.put = function (...args) {
				if (this.transaction.db.name === "glowcap-loam-abort-proof" && ++writes === 3) {
					throw new DOMException("injected quota refusal", "QuotaExceededError");
				}
				return original.apply(this, args);
			};
			try {
				await binding.aborted_creation();
			} finally {
				IDBObjectStore.prototype.put = original;
			}
			return { before, after: await count(), writes };
		})
	);
	assert.equal(counts.before, 1);
	assert.equal(counts.after, 1, "a mid-batch quota refusal persists no owner, grant or content row");
	assert.equal(counts.writes, 3);
	console.log(
		"Loam browser lifecycle, page reload, cold discovery, exclusive ownership, callback retirement, abandoned observer and quota rollback passed.",
	);
	if (samples) {
		for (const [name, values] of Object.entries(samples)) {
			assert.ok(values.length > 0, `missing ${name} samples`);
			values.sort((a, b) => a - b);
			const percentile = (fraction) => values[Math.ceil(values.length * fraction) - 1].toFixed(2);
			const median = percentile(0.5);
			console.log(
				`${name} samples=${values.length} p50_ms=${median} p95_ms=${percentile(0.95)} max_ms=${percentile(1)}`,
			);
		}
	}
} finally {
	await browser.close();
	server.close();
	await once(server, "close");
}

// This runs inside the proof page. Measure dispatch to completion, including
// time queued behind another transaction, and the gaps between frame callbacks.
async function measureStorage(saved) {
	const name = "glowcap-loam-browser-proof";
	const samples = { readonly: [], readwrite: [], idle: [], busy: [] };
	const frame = () => new Promise((resolve) => requestAnimationFrame(() => resolve(performance.now())));
	let last = await frame();
	for (let i = 0; i < 32; i++) {
		const now = await frame();
		samples.idle.push(now - last);
		last = now;
	}

	const original = IDBDatabase.prototype.transaction;
	IDBDatabase.prototype.transaction = function (...args) {
		const start = performance.now();
		const transaction = original.apply(this, args);
		if (this.name === name) {
			transaction.addEventListener("complete", () => samples[transaction.mode].push(performance.now() - start), {
				once: true,
			});
		}
		return transaction;
	};
	let active = true;
	const frames = async () => {
		while (active) {
			const now = await frame();
			samples.busy.push(now - last);
			last = now;
		}
	};
	const reading = frames();
	try {
		return { result: await binding.operations(saved), samples };
	} finally {
		active = false;
		IDBDatabase.prototype.transaction = original;
		await reading;
	}
}
