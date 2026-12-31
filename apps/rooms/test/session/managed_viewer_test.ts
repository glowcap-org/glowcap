// Viewer failures retain the accepted projection, original cursor and exact
// wrapper ownership. Rust browser proofs separately exercise actual authority.
import { operationOf, timedOutOutcome } from "../support/managed_link.ts";
import { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";
import { assert, assertEquals } from "../assert.ts";
import { ActivityDelivery, releaseActivity } from "../../web/ui/session/managed/activity.ts";
import type {
	ActivityNotice,
	ActivityPage,
	ActivityRead,
	ObservationView,
} from "../../web/ui/session/managed/model.ts";
import { ManagedOperation } from "../../web/ui/session/managed/changes/operation.ts";
import { completeResult } from "../../web/ui/session/managed/changes/completion.ts";
import type {
	RoomsManagedApplication,
	RoomsManagedFile,
	RoomsManagedIncoming,
	RoomsManagedWorkspace,
} from "../../../../zig-out/wasm/rooms/rooms_browser.js";

import { until, within } from "../support/wait.ts";
import { LocalRefusal } from "../../lib/text/failure.ts";
import { managedSessionText } from "../../lib/text/managed_session.ts";
import { deferred, parkedReceive, snapshot, viewer } from "../support/managed_viewer.ts";
import { FakeClock, fakeHandle } from "../support/managed_link.ts";
import { FIRST_LINK } from "../../web/ui/session/managed/link/link_port.ts";

const FIRST = { generation: FIRST_LINK };

for (
	const consumer of ["readNow", "readBeforeSending", "candidateNow", "candidateBeforeSending", "command"] as const
) {
	Deno.test(`${consumer} uses the accepted revision when an older snapshot finishes later`, async () => {
		const older = deferred<ReturnType<typeof snapshot>>();
		const started = deferred<void>();
		let reads = 0;
		let prepared = "";
		const latest = { ...snapshot(), revision: "2" };
		const session = viewer({
			snapshot: () => {
				if (++reads !== 1) return Promise.resolve(latest);
				started.resolve();
				return older.promise;
			},
			prepareCommand: (_id: string, revision: string) => {
				prepared = revision;
				return Promise.resolve({
					submit: () => Promise.resolve({ status: "committed" }),
					status: () => Promise.resolve("committed"),
					free() {},
				});
			},
		});
		try {
			const reading = consumer === "command" ? session.command("select", ["room"]) : session[consumer]();
			await started.promise;
			await session.readNow();
			older.resolve(snapshot());
			const result = await reading;
			if (result instanceof ManagedOperation) {
				session.finish(result);
				assertEquals(prepared, "2");
			} else {
				assertEquals(result.revision, "2");
				if (consumer.startsWith("candidate")) assert(result !== latest, "editable candidates own their copy");
			}
			assertEquals(session.current, latest);
			assertEquals(reads, consumer === "command" ? 3 : 2, "reuse accepted evidence without another read");
		} finally {
			await session.close();
		}
	});
}

Deno.test("managed command admission reads past a delayed presentation revision", async () => {
	let current = snapshot();
	let prepared = "";
	const session = viewer({
		snapshot: () => Promise.resolve(current),
		prepareCommand: (_operation: string, revision: string) => {
			prepared = revision;
			return Promise.resolve({
				submit: () => Promise.resolve({ status: "committed" }),
				status: () => Promise.resolve("committed"),
				originalIntent: () => ["operation", Number(revision), "select", ["room"]],
				free() {},
			});
		},
	});
	await session.readNow();
	current = { ...snapshot(), revision: "2" };
	assertEquals(session.current?.revision, "1");
	const operation = await session.command("select", ["room"]);
	assertEquals(prepared, "2");
	session.finish(operation);
	await session.close();
});

Deno.test("cold managed result adoption survives a lost acknowledgement and later workspace changes", async () => {
	let current = snapshot();
	current.intent.directories.push({
		id: "directory",
		access: "access",
		home: true,
		nick: "nick",
		nickAllocation: "exact",
		standing: null,
	});
	const session = viewer({ snapshot: () => Promise.resolve(current) });
	let adopted = false;
	let acquisitions = 0;
	const recovered = () =>
		operationOf(
			"original",
			{
				originalIntent: () => ["original", 1, "openManagedRoom", ["directory", "Room"]],
				adopted: () => Promise.resolve(adopted),
				result: () => Promise.resolve({ room: "original-room", control: "original-control" }),
				prepareCreatedRoomAcquisition: (
					_revision: string,
					_mappings: string,
					_releases: string,
					intent: string,
				) => Promise.resolve({
					submit: () => {
						acquisitions++;
						current = { ...current, intent: JSON.parse(intent) };
						adopted = true;
						return Promise.reject(new Error("lost adoption acknowledgement"));
					},
					free() {},
				}),
			},
		);
	const lost = await completeResult(session, recovered()).then(() => null, (error: unknown) => error);
	assert(
		lost instanceof Error && lost.message.includes(managedSessionText.resultAcquisition),
		`the lost acknowledgement was not answered as a result to recover: ${lost}`,
	);
	assert(adopted, "the first adoption committed before its acknowledgement was lost");
	assertEquals(current.intent.conversations.length, 1);
	current.intent.standing = "later change";
	await completeResult(session, recovered());
	assertEquals(acquisitions, 1);
	assertEquals(current.intent.conversations[0].id, "original");
	assertEquals(current.intent.standing, "later change");
	await session.close();
});

for (const failure of ["receive", "projection"]) {
	Deno.test(`managed observation retries a failed ${failure} without waiting for another change`, async () => {
		const accepted = snapshot();
		const reported = deferred<void>();
		const recovered = deferred<void>();
		const update: ObservationView = {
			cursor: new Uint8Array(56),
			source: { status: "active", effective: { permissions: ["observeWorkspace"] } },
			changed: true,
			resync: false,
		};
		const parked = parkedReceive(update);
		let snapshots = 0;
		let receives = 0;
		let registrations = 0;
		let fail = true;
		const observation = {
			confirmed: () => {
				snapshots++;
				if (failure === "projection" && snapshots > 1 && fail) {
					return Promise.reject(new Error("snapshot unavailable"));
				}
				return Promise.resolve({ ...update, snapshot: accepted });
			},
			receive: (cursor: Uint8Array) => {
				assert(cursor === update.cursor, "retry must keep the accepted cursor");
				receives++;
				if (failure === "receive" && fail) return Promise.reject(new Error("receive failed"));
				return receives === 1 ? Promise.resolve(update) : parked.promise;
			},
			cancel: parked.cancel,
			free() {},
		};
		const session = viewer({
			prepareObservation: () => {
				registrations++;
				return Promise.resolve({ submit: () => Promise.resolve(observation), free() {} });
			},
		}, () => reported.resolve());
		await session.start();
		await within(reported.promise, "the observation failure");
		assertEquals(receives, 1);
		assertEquals(session.freshness, "stale");
		assertEquals(session.current, accepted);
		assertEquals(registrations, 1);
		fail = false;
		const stop = session.subscribe(() => {
			if (!fail && session.updatesFailure == null) recovered.resolve();
		});
		session.retryUpdates();
		assertEquals(session.updatesRetrying, true);
		await within(recovered.promise, "the retry to restore updates");
		assertEquals(session.freshness, "current");
		assertEquals([session.updatesRetrying, session.updatesFailure], [false, null]);
		assertEquals(registrations, 1);
		stop();
		await session.close();
	});
}

Deno.test("withdrawing access fences a workspace read already in flight", async () => {
	const clock = new FakeClock();
	const poll = deferred<ObservationView>();
	const late = deferred<ReturnType<typeof snapshot>>();
	const wake = deferred<ObservationView>();
	const first: ObservationView = {
		cursor: new Uint8Array(56),
		source: { status: "active", effective: { permissions: ["observeWorkspace"] } },
		changed: true,
		resync: false,
	};
	const parked = parkedReceive(first);
	let polls = 0;
	const observation = {
		confirmed: () => Promise.resolve({ ...first, snapshot: snapshot() }),
		poll: () => {
			polls++;
			return poll.promise;
		},
		receive: (cursor: Uint8Array) => cursor === first.cursor ? wake.promise : parked.promise,
		cancel: parked.cancel,
		free() {},
	};
	const session = viewer(
		{
			prepareObservation: () => Promise.resolve({ submit: () => Promise.resolve(observation), free() {} }),
			snapshot: () => late.promise,
		},
		undefined,
		{},
		true,
		clock,
	);
	await session.start();
	clock.advance(30_000);
	const pending = Promise.allSettled([session.readNow(), session.whenReady(() => true, "invite-route-pending")]);
	assertEquals(polls, 1);
	wake.resolve({ ...first, cursor: new Uint8Array(56).fill(1), source: { status: "revoked" } });
	await until(() => session.freshness === "unavailable", "access withdrawal");
	late.resolve(snapshot());
	for (const result of await within(pending, "revocation to end both operations")) {
		assert(
			result.status === "rejected" && LocalRefusal.is(result.reason, "access-changed"),
			"revocation explains the refusal",
		);
	}
	assertEquals([session.access.status, session.withdrawn], ["revoked", true]);
	assertEquals((await Promise.allSettled([session.readNow()]))[0].status, "rejected");
	assertEquals(session.current, null);
	poll.resolve({ ...first, changed: false });
	await session.close();
	assertEquals(session.current, null);
});

Deno.test("activity failure waits for another change before retrying its exact reader", async () => {
	const update: ObservationView = {
		cursor: new Uint8Array(56),
		source: { status: "active", effective: { permissions: ["observeWorkspace"] } },
		changed: true,
		resync: false,
	};
	const parked = parkedReceive(update);
	const reported = deferred<void>();
	const activity = deferred<ActivityRead>();
	let reads = 0;
	let readers = 0;
	const reader = {
		read: (cursor: string) => {
			assertEquals(cursor, "");
			reads++;
			// Park a mistaken second read so the regression cannot starve the
			// harness the way a permanently refused live connection would.
			return reads === 1 ? Promise.reject(new Error("connection ended")) : activity.promise;
		},
		cancel: () => {
			activity.resolve({ cursor: "", head: "", gap: false });
			return Promise.resolve();
		},
		free() {},
	};
	const session = viewer({
		snapshot: () => Promise.resolve(snapshot()),
		prepareObservation: () =>
			Promise.resolve({
				submit: () =>
					Promise.resolve({
						confirmed: () => Promise.resolve({ ...update, snapshot: snapshot() }),
						receive: () => parked.promise,
						cancel: parked.cancel,
						free() {},
					}),
				free() {},
			}),
		activityReader: () => {
			readers++;
			return Promise.resolve(reader);
		},
	}, () => reported.resolve());
	const stop = session.onActivity(() => {});
	try {
		await session.start();
		await reported.promise;
		for (let turn = 0; turn < 20; turn++) await Promise.resolve();
		assertEquals(reads, 1, "reporting a failed read must not trigger another read");
		session.retryUpdates();
		for (let turn = 0; turn < 20; turn++) await Promise.resolve();
		assertEquals([reads, readers], [2, 1], "an explicit retry retains the exact reader and cursor");
	} finally {
		stop();
		activity.resolve({ cursor: "", head: "", gap: false });
		await session.close();
	}
});

Deno.test("managed close drains preparation and releases a late command exactly once", async () => {
	const preparing = deferred<unknown>();
	const started = deferred<void>();
	let released = 0;
	const session = viewer({
		snapshot: () => Promise.resolve(snapshot()),
		prepareCommand: () => {
			started.resolve();
			return preparing.promise;
		},
	});
	const command = session.command("select", ["original-conversation"]);
	const result = Promise.allSettled([command]);
	await started.promise;
	const closing = session.close();
	preparing.resolve({ free: () => released++ });
	await closing;
	assertEquals((await result)[0].status, "rejected");
	assertEquals(released, 1);
	await session.close();
	assertEquals(released, 1);
});

Deno.test("managed activity custody transfers all handles once across presentation failure", () => {
	let released = 0;
	const release = () => released++;
	const page: ActivityPage<unknown> = {
		cursor: "original",
		event: {
			at: 0,
			target: { kind: "room", id: "room" },
			notice: {},
			files: [fakeHandle<RoomsManagedFile>({ free: release })],
			authority: fakeHandle<RoomsManagedIncoming>({ free: release }),
			route: fakeHandle<RoomsManagedIncoming>({ free: release }),
		},
	};
	const rejected = new ActivityDelivery(page, false, FIRST);
	rejected.close();
	rejected.close();
	assertEquals(released, 3);
	const offered = new ActivityDelivery(page, false, FIRST);
	const accepted = offered.take();
	offered.close();
	assertEquals(released, 3, "the reader cannot release handles after ownership transfers");
	releaseActivity(accepted);
	assertEquals(released, 6);
});

Deno.test("managed workspace selection rejects a different gesture while original preparation waits", async () => {
	const attaching = deferred<RoomsManagedWorkspace>();
	let preparations = 0;
	const custody = fakeHandle<RoomsManagedWorkspace>({
		free() {},
		prepareSelectWorkspace: () => {
			preparations++;
			return Promise.resolve({ submit: () => Promise.resolve({ status: "committed" }), free() {} });
		},
	});
	const application = fakeHandle<RoomsManagedApplication>({
		attachWorkspace: () => attaching.promise,
		close: () => Promise.resolve(),
		free() {},
	});
	const session = new ManagedRoomsSession(application, custody, custody, () => {});
	const first = session.selectWorkspace("original");
	let refusal: unknown = null;
	try {
		await session.selectWorkspace("replacement");
	} catch (error) {
		refusal = error;
	}
	assert(
		LocalRefusal.is(refusal, "session-switch-in-progress"),
		"a replacement cannot borrow the first gesture's success",
	);
	attaching.resolve(fakeHandle<RoomsManagedWorkspace>({ free() {} }));
	await first;
	assertEquals(preparations, 1);
	await session.close();
});

Deno.test("managed recovery coalesces the original completion across concurrent callers", async () => {
	let recoveries = 0;
	let completions = 0;
	const completion = deferred<void>();
	const entered = deferred<void>();
	const session = viewer({
		snapshot: () => Promise.resolve(snapshot()),
		prepareCommand: () =>
			Promise.resolve({
				submit: () => Promise.resolve(timedOutOutcome()),
				status: () => Promise.resolve("committed"),
				free() {},
			}),
		recoverEffect: () =>
			Promise.resolve({
				status: () => Promise.resolve("pending"),
				resume: () => {
					recoveries++;
					return Promise.resolve("committed");
				},
				free() {},
			}),
	});
	await session.readNow();
	await Promise.allSettled([
		session.execute("original", () => session.command("select", [], "original"), async (operation) => {
			completions++;
			entered.resolve();
			await completion.promise;
			session.finish(operation);
		}),
	]);
	const first = session.completeOperation("original");
	const second = session.completeOperation("original");
	assert(first === second, "recovery must join the original completion, including its acquisition");
	await entered.promise;
	assertEquals(recoveries, 0, "the retained committed request completes without privileged recovery");
	assertEquals(completions, 1);
	completion.resolve();
	await first;
	assertEquals(session.pending, []);
	await session.close();
});

Deno.test("managed result recovery joins acquisition preparation and close drains its late wrapper", async () => {
	const preparing = deferred<unknown>();
	let submissions = 0;
	let freed = 0;
	const operation = operationOf(
		"original",
		{
			prepareResultAcquisition: () => preparing.promise,
			free() {
				freed++;
			},
		},
	);
	const first = operation.acquire(snapshot(), []);
	assert(
		operation.retryAcquisition() === first,
		"recovery must join a preparation that has not returned its wrapper",
	);
	const refused = Promise.allSettled([first]);
	const closing = operation.close();
	preparing.resolve({
		submit() {
			submissions++;
			return Promise.resolve();
		},
		free() {
			freed++;
		},
	});
	await closing;
	assertEquals((await refused)[0].status, "rejected");
	assertEquals(submissions, 0, "shutdown cannot submit a late acquisition");
	assertEquals(freed, 2);
});

const handedNotices: ActivityNotice[] = [{ kind: "handRoom", label: "Room" }, {
	kind: "handArchive",
	directory: "dir",
	scope: "room",
	conversation: "garden",
}];
for (const notice of handedNotices) {
	Deno.test(`managed ${notice.kind} arrival whose redraw read fails after commitment is received once, with a notice`, async () => {
		const accepted = snapshot();
		accepted.intent.conversations.push({
			kind: "direct",
			id: "dm",
			directory: "dir",
			peer: "peer",
			access: null,
			closed: false,
			draft: "",
		});
		let preparations = 0;
		let submissions = 0;
		let failRefresh = false;
		const notices: string[] = [];
		const session = viewer({
			snapshot: () =>
				failRefresh
					? Promise.reject(new Error("projection unavailable after commit"))
					: Promise.resolve(accepted),
		}, (source) => notices.push(source));
		await session.readNow();
		const page: ActivityPage = {
			cursor: "original-cursor",
			event: {
				at: 0,
				target: { kind: "direct", id: "dm" },
				notice,
				authority: fakeHandle<RoomsManagedIncoming>({
					prepareAcquisition: (
						_revision: string,
						destination: string,
						releases: string,
						intent: string,
						source: string,
					) => {
						assertEquals(
							JSON.parse(destination).role,
							notice.kind === "handRoom" ? "roomAccess" : "archiveAccess",
						);
						assertEquals(JSON.parse(source).role, "sessionAccess");
						assertEquals(JSON.parse(releases), []);
						preparations++;
						return Promise.resolve({
							submit() {
								submissions++;
								accepted.intent = JSON.parse(intent);
								failRefresh = true;
								return Promise.resolve({ status: "committed" });
							},
							free() {},
						});
					},
				}),
			},
		};
		// The arrival committed and only the redraw failed, so the press is done
		// and says so with a notice. Nothing is held for a second attempt.
		assertEquals((await Promise.allSettled([session.actions.receive(page, FIRST)]))[0].status, "fulfilled");
		assertEquals(notices, [managedSessionText.changeUnread]);
		assertEquals(session.actions.recoverable, []);
		failRefresh = false;
		await session.actions.receive(page, FIRST);
		assertEquals(preparations, 1);
		assertEquals(submissions, 1);
		assertEquals(
			notice.kind === "handRoom" ? accepted.intent.invitations.length : accepted.intent.archiveShares?.length,
			1,
		);
		await session.close();
	});
}

Deno.test("managed acquisition refusal wakes recovery and retry retires the original wrapper", async () => {
	let fail = true;
	let freed = 0;
	const session = viewer({
		snapshot: () => Promise.resolve(snapshot()),
		prepareDirectory: () =>
			Promise.resolve({
				submit: () =>
					fail
						? Promise.reject(new Error("missing acknowledgement"))
						: Promise.resolve({ status: "committed" }),
				free: () => {
					freed++;
				},
			}),
	});
	const notices: string[][] = [];
	const stop = session.subscribe(() => notices.push([...session.actions.recoverable]));
	try {
		const result = await Promise.allSettled([
			session.actions.directory("exact", "route", { kind: "exact", name: "ada" }, true),
		]);
		assertEquals(result[0].status, "rejected");
		assertEquals(notices, [[], ["directory:exact"]]);
		assertEquals(freed, 0);
		fail = false;
		await session.actions.recoverAcquisition("directory:exact");
		assertEquals(notices.slice(1, 3), [["directory:exact"], []]);
		assertEquals(freed, 1);
	} finally {
		stop();
		await session.close();
	}
});

Deno.test("shared reads enforce capacity, drain before retirement and reject new work", async () => {
	const session = viewer({});
	const held = deferred<void>();
	let calls = 0;
	const read = (key: string) =>
		session.reads.run(key, () => {
			calls++;
			return held.promise;
		});
	const first = read("same");
	assertEquals(read("same") === first, true);
	const tasks = [first, ...Array.from({ length: 7 }, (_, index) => read(String(index)))];
	const [full] = await Promise.allSettled([read("overflow")]);
	assertEquals([full.status, calls, session.reads.active], ["rejected", 8, 8]);
	let closed = false;
	const closing = session.close().then(() => closed = true);
	await Promise.resolve();
	assertEquals(closed, false);
	held.resolve();
	await Promise.all(tasks);
	await closing;
	assertEquals(session.reads.active, 0);
	assertEquals((await Promise.allSettled([read("after-close")]))[0].status, "rejected");
});
