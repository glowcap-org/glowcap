// IndexedDB owns physical atomicity; the synchronous planner owns record laws.
// Each continuation runs in an active request event. A promise settles only at
// a terminal transaction event, so dropping its Rust observer cannot cancel I/O.

// Each Store's exclusive Web Lock is this prefix and its database name.
const CUSTODY = "glowcap-loam:";
const FENCE = "glowcap-storage-fence:";

function durable() {
	if (!globalThis.navigator?.locks || !globalThis.indexedDB) {
		throw new Error("durable Loam requires IndexedDB and Web Locks");
	}
}

export function claim(name) {
	return lock(CUSTODY + name, "exclusive");
}

export function fence(name, shared) {
	return lock(FENCE + name, shared ? "shared" : "exclusive");
}

async function lock(name, mode) {
	durable();
	let release;
	let answer;
	let refusal;
	const ready = new Promise((resolve, reject) => {
		answer = resolve;
		refusal = reject;
	});
	const held = new Promise((resolve) => {
		release = resolve;
	});
	const ownership = navigator.locks.request(
		name,
		{ mode, ifAvailable: true },
		async (lock) => {
			answer(lock);
			if (lock !== null) await held;
		},
	);
	ownership.catch(refusal);
	return (await ready) === null ? null : { release, ownership };
}

export function release(claim) {
	claim.release();
	return claim.ownership;
}

export async function open(name, create, held) {
	const lease = held ?? await claim(name);
	if (lease === null) return null;
	const { release, ownership } = lease;
	try {
		const database = await new Promise((resolve, reject) => {
			const request = indexedDB.open(name, 1);
			let abandoned = false;
			request.onupgradeneeded = () => {
				if (!create || request.transaction.db.objectStoreNames.length !== 0) {
					request.transaction.abort();
					return;
				}
				request.result.createObjectStore("rows");
			};
			request.onblocked = () => {
				abandoned = true;
				reject(new Error("Loam database open is blocked"));
			};
			request.onerror = () => reject(request.error);
			request.onsuccess = () => {
				if (abandoned) {
					request.result.close();
					return;
				}
				resolve(request.result);
			};
		});
		if (database.objectStoreNames.length !== 1 || !database.objectStoreNames.contains("rows")) {
			database.close();
			throw new Error("unsupported Loam database schema");
		}
		try {
			await verifyMetadata(database);
		} catch (error) {
			database.close();
			throw error;
		}
		const owner = { database, release, ownership, closed: false, active: 0, durability: "strict" };
		database.onversionchange = () => {
			owner.closed = true;
			database.close();
		};
		database.onclose = () => {
			owner.closed = true;
		};
		return owner;
	} catch (error) {
		release();
		await ownership;
		throw error;
	}
}

// The Web Lock excludes another Store claimant through this read and the
// subsequent metadata claim. Probe one key, never the application population.
// Absent identity/allocator metadata over surviving rows requires explicit
// repair, and cannot authorize either create or bootstrap to reset authority.
function verifyMetadata(database) {
	return new Promise((resolve, reject) => {
		const transaction = database.transaction("rows", "readonly");
		const rows = transaction.objectStore("rows");
		let failure;
		transaction.oncomplete = () => failure ? reject(failure) : resolve();
		transaction.onabort = () => reject(transaction.error);
		const metadata = rows.get(new Uint8Array([109]));
		metadata.onsuccess = () => {
			if (metadata.result !== undefined) return;
			const first = rows.openKeyCursor();
			first.onsuccess = () => {
				if (first.result) failure = new Error("Loam rows exist without identity and allocator metadata");
			};
		};
	});
}

// The Stores some context on this origin holds, from the lock manager's
// snapshot. Listing claims no lock.
export async function held() {
	durable();
	const { held = [] } = await navigator.locks.query();
	return held.flatMap(({ name }) => name?.startsWith(CUSTODY) ? [name.slice(CUSTODY.length)] : []);
}

// The Rust caller holds the name's lock through this terminal event. A
// connection outside that custody can delay the request, which stays admitted.
export async function erase(name, blocked) {
	durable();
	return await new Promise((resolve, reject) => {
		const request = indexedDB.deleteDatabase(name);
		request.onblocked = blocked;
		request.onsuccess = () => resolve();
		request.onerror = () => reject(request.error);
	});
}

export function quiescent(owner) {
	if (owner.active !== 0) throw new Error("Loam database transactions are still active");
}

export function close(owner) {
	quiescent(owner);
	owner.closed = true;
	owner.database.onversionchange = null;
	owner.database.onclose = null;
	owner.database.close();
	owner.release();
	return owner.ownership;
}

// Transactions whose write the database refused for lack of room. The
// refusal crosses Rust and Zig as a code, so its cause is kept here.
const full = new WeakSet();

export function put(rows, key, value) {
	try {
		if (value == null) rows.delete(key);
		else rows.put(value, key);
	} catch (error) {
		if (error?.name === "QuotaExceededError") full.add(rows.transaction);
		throw error;
	}
}

// The least key after every key that starts with `prefix`, or undefined when
// every byte is 0xFF (the range then has no upper bound).
function successor(prefix) {
	const bytes = Uint8Array.from(prefix);
	let end = bytes.length;
	while (end > 0 && bytes[end - 1] === 0xff) end--;
	if (end === 0) return undefined;
	bytes[end - 1]++;
	return bytes.subarray(0, end);
}

export function execute(owner, write, step) {
	if (owner.closed) return Promise.reject(new Error("Loam database is closed"));
	return new Promise((resolve) => {
		const transaction = owner.database.transaction(
			"rows",
			write ? "readwrite" : "readonly",
			write ? { durability: "strict" } : undefined,
		);
		const rows = transaction.objectStore("rows");
		owner.active++;
		let failure;
		let planned = false;
		let terminal = false;
		let pending;
		const finish = (aborted) => {
			if (terminal) return;
			terminal = true;
			transaction.oncomplete = null;
			transaction.onabort = null;
			if (pending) pending.onsuccess = null;
			pending = undefined;
			owner.active--;
			const error = failure || transaction.error || (!planned && new Error("Loam transaction had no plan"));
			// A write the database aborted for lack of room committed nothing.
			const refused = write && aborted &&
				(full.has(transaction) || transaction.error?.name === "QuotaExceededError");
			resolve({
				outcome: refused ? 3 : aborted ? 1 : error ? (write ? 2 : 1) : 0,
				error: error ? String(error) : "",
			});
		};
		transaction.oncomplete = () => finish(false);
		transaction.onabort = () => finish(true);
		const advance = (key, value, cursor = false) => {
			try {
				const plan = step(rows, key, value, cursor);
				if (plan[0] === 2) {
					const prefix = plan[1];
					const after = plan[2];
					const lower = after ?? prefix;
					const upper = successor(prefix);
					const range = upper
						? IDBKeyRange.bound(lower, upper, after != null, true)
						: IDBKeyRange.lowerBound(lower, after != null);
					const request = rows.openCursor(range, "next");
					pending = request;
					request.onsuccess = () => {
						const found = request.result;
						request.onsuccess = null;
						pending = undefined;
						// IndexedDB returns binary keys as ArrayBuffers.
						if (found) advance(new Uint8Array(found.key), found.value, true);
						else advance(undefined, undefined, true);
					};
				} else if (plan[0] === 0) {
					const missing = plan[1];
					const request = rows.get(missing);
					pending = request;
					request.onsuccess = () => {
						const input = request.result;
						request.onsuccess = null;
						pending = undefined;
						advance(missing, input);
					};
				} else if (plan[0] === 1) {
					planned = true;
				} else throw new Error("invalid Loam transaction plan");
			} catch (error) {
				failure = error;
				try {
					transaction.abort();
				} catch { /* Keep callbacks until the actual terminal event. */ }
			}
		};
		if (write && transaction.durability !== "strict") {
			failure = new Error("strict IndexedDB durability is unavailable");
			transaction.abort();
		} else {
			advance(undefined, undefined);
		}
	});
}

/** The origin's usage and quota in bytes, or null where the browser does not say. */
export async function estimate() {
	const figures = await globalThis.navigator?.storage?.estimate?.();
	return figures?.usage == null || figures.quota == null ? null : [figures.usage, figures.quota];
}
