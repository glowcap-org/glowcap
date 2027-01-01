// A pasted room link is one retained workspace transaction, including nickname
// selection and first directory acquisition. Refusal exposes no partial intent.
import { LOCAL_REFUSALS } from "../../../../lib/text/local_refusals.ts";
import { sessionNotices } from "../../../../lib/text/session_notices.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import { deferred, snapshot, viewer } from "../../../support/viewer.ts";
import { actionSession, fakeHandle, oneLink, operationOf, timedOutOutcome } from "../../../support/attached_link.ts";
import { OPEN_ROOM_POLICY, type RoomPolicy } from "../../../../lib/room/policy.ts";
import { SessionOperation } from "../../../../web/ui/session/changes/operation.ts";
import type { WorkspaceSnapshot } from "../../../../web/ui/session/model.ts";
import { SessionRequests } from "../../../../web/ui/session/requests.ts";
import { initializeApplication } from "../../../support/application.ts";

await initializeApplication();

Deno.test("a direct opening makes one call and waits for its inbox or failure", async () => {
	for (const closing of [false, true]) {
		const submitted = deferred<void>();
		const answer = Promise.withResolvers<{ inbox: string }>();
		const current = snapshot();
		current.intent.directories.push({
			id: "directory",
			access: "access",
			source: "source",
			name: "name",
			inbox: "callback",
			home: true,
			nick: "ada",
			nickAllocation: "exact",
			standing: null,
		});
		const openings: string[] = [];
		const workspace = {
			directoryReader: () => Promise.resolve({ memberRegistration: () => Promise.resolve("peer"), free() {} }),
		};
		const session = actionSession(workspace, {
			readBeforeSending: () => Promise.resolve(current),
			readNow: () => Promise.resolve(current),
			command: (_name: string, args: string[]) => {
				openings.push(args[3]);
				submitted.resolve();
				return Promise.resolve(
					fakeHandle<SessionOperation>({ id: "conversation", result: () => answer.promise }),
				);
			},
			completeResult: async (command) => {
				await command.result();
				current.intent.conversations.push({
					kind: "direct",
					id: "conversation",
					directory: "directory",
					peer: "bob",
					access: "adopted",
					closed: false,
					draft: "",
					introduction: {
						access: "access",
						name: "name",
						callback: "callback",
						nick: "ada",
						registration: "peer",
						opening: openings[0],
					},
				});
			},
		});
		const work = new SessionRequests(session, oneLink(workspace)).direct("directory", "bob");
		const completion = Promise.allSettled([work]);
		await submitted.promise;
		assertEquals(openings.length, 1);
		assertEquals(current.intent.conversations.length, 0);
		if (closing) answer.reject(new Error("directory connection closed"));
		else answer.resolve({ inbox: "inbox" });
		const [result] = await completion;
		assertEquals(result.status, closing ? "rejected" : "fulfilled");
		assertEquals(openings.length, 1, "no completion path dispatches another introduction");
		assertEquals(current.intent.conversations.length, closing ? 0 : 1);
		assert(openings[0].length > 0, "one opening identity was minted");
	}
});

Deno.test("named direct contact reuses the open row of the current registration under any contact", async () => {
	for (const change of ["none", "peer", "local", "manual", "lookup", "prepare"]) {
		const current = snapshot();
		current.intent.directories.push({
			id: "directory",
			access: "directory-access",
			source: "source",
			name: "current-name",
			inbox: "current-callback",
			home: true,
			nick: "ada",
			nickAllocation: "exact",
			standing: null,
		});
		current.intent.conversations.push({
			kind: "direct",
			id: "old-conversation",
			directory: "directory",
			peer: "bob",
			source: "source",
			access: "held-old-route",
			closed: false,
			draft: "",
			introduction: change === "manual" ? undefined : {
				access: "directory-access",
				name: change === "local" ? "old-name" : "current-name",
				callback: "current-callback",
				nick: "ada",
				opening: "old-opening",
				registration: change === "peer" || change === "prepare" ? "old-peer" : "current-peer",
			},
		});
		const calls: string[] = [];
		let opening = "";
		const workspace = {
			directoryReader: () =>
				Promise.resolve({
					memberRegistration: () => {
						calls.push("lookup");
						if (change === "lookup") current.intent.directories[0].name = "replacement-name";
						return Promise.resolve("current-peer");
					},
					free: () => calls.push("free"),
				}),
		};
		const session = actionSession(workspace, {
			readBeforeSending: () => Promise.resolve(structuredClone(current)),
			readNow: () => Promise.resolve(structuredClone(current)),
			command: (
				name: string,
				args: string[],
				_operation: string,
				validate: (snapshot: WorkspaceSnapshot) => void,
			) => {
				assertEquals([name, args.slice(0, 3)], ["startDirect", ["directory", "bob", "current-peer"]]);
				assertEquals(typeof args[3], "string");
				opening = args[3];
				if (change === "prepare") current.intent.directories[0].name = "replacement-name";
				validate(current);
				calls.push("introduce");
				return Promise.resolve(fakeHandle<SessionOperation>({
					id: "new-conversation",
					result: () => Promise.resolve({ inbox: "actual-result" }),
				}));
			},
			completeResult: () => {
				calls.push("acquire");
				current.intent.conversations.push({
					kind: "direct",
					id: "new-conversation",
					directory: "directory",
					peer: "bob",
					access: "adopted",
					closed: false,
					draft: "",
					introduction: {
						access: "directory-access",
						name: "current-name",
						callback: "current-callback",
						nick: "ada",
						registration: "current-peer",
						opening,
					},
				});
				return Promise.resolve();
			},
		});
		const direct = new SessionRequests(session, oneLink(workspace)).direct("directory", "bob");
		if (change === "lookup" || change === "prepare") {
			await direct.then(() => {
				throw new Error("replaced registration was reused");
			}, (error) => {
				assertEquals(error.message, LOCAL_REFUSALS["registration-changed"].summary);
			});
			assertEquals(calls, ["lookup", "free"]);
			continue;
		}
		// A row introduced under the directory's earlier name still reaches the
		// member, so only another registration or no introduction opens anew.
		const reused = change === "none" || change === "local";
		assertEquals(await direct, reused ? "old-conversation" : "new-conversation");
		assertEquals(calls, reused ? ["lookup", "free"] : ["lookup", "free", "introduce", "acquire"]);
	}
});

for (const existing of [true, false]) {
	Deno.test(`managed room-link acquisition ${existing ? "updates" : "creates"} its directory atomically`, async () => {
		const accepted = snapshot();
		const directory = "ocapn://127.0.0.1%3A1234.tcp";
		if (existing) {
			accepted.intent.directories.push({
				id: directory,
				access: "directory-access",
				source: "original-source",
				home: true,
				nick: "visitor",
				nickAllocation: "automatic",
				assignedNick: "visitor-2",
				standing: null,
			});
		}
		const original = structuredClone(accepted);
		const started = deferred<void>();
		const finish = deferred<void>();
		let candidate: WorkspaceSnapshot["intent"] | undefined;
		const prepared = () => {
			assert(candidate != null, "the acquisition was prepared");
			return candidate;
		};
		let preparations = 0;
		let submissions = 0;
		let frees = 0;
		const session = viewer({
			snapshot: () => Promise.resolve(accepted),
			custodyRecipe: () => Promise.resolve("ocapn://127.0.0.1%3A1234.tcp/s/cm9vbQ"),
			prepareAcquisition: (
				revision: string,
				imports: string,
				releases: string,
				intent: string,
				source: string,
			) => {
				preparations++;
				assertEquals(revision, original.revision);
				assertEquals(JSON.parse(releases), []);
				candidate = JSON.parse(intent);
				const imported = JSON.parse(imports);
				assertEquals(
					imported.map((row: { coordinate: { role: string } }) => row.coordinate.role),
					existing ? ["roomAccess"] : ["directoryAccess", "roomAccess"],
				);
				const initiating = JSON.parse(source);
				assertEquals(initiating.role, "sessionAccess");
				assertEquals(prepared().conversations[0].source, initiating.key);
				if (!existing) assertEquals(prepared().directories[0].source, initiating.key);
				return Promise.resolve({
					async submit() {
						submissions++;
						started.resolve();
						await finish.promise;
						if (submissions === 1) return timedOutOutcome();
						accepted.intent = prepared();
						return { status: "committed" };
					},
					free() {
						frees++;
					},
				});
			},
		});
		await session.readNow();
		const joining = session.requests.roomLink(directory, "ocapn://127.0.0.1%3A1234.tcp/s/cm9vbQ", "garden", {
			route: "127.0.0.1:1234",
			nick: { kind: "exact", name: "visitor" },
			home: true,
		});
		await started.promise;
		assertEquals(accepted, original, "pending acquisition leaked a nickname or directory change");
		assertEquals(prepared().directories[0].nick, "visitor");
		assertEquals(prepared().directories[0].nickAllocation, "exact");
		assertEquals(prepared().directories[0].assignedNick, undefined);
		const selected = prepared().conversations[0];
		assert(selected.kind === "room", "The acquired conversation must be a room");
		assertEquals(selected.name, "garden");
		finish.resolve();
		await joining.then(
			() => {
				throw new Error("The first submission must report its refusal");
			},
			(error) => assertEquals(error.message, sessionNotices.acquisitionUnknown),
		);
		assertEquals(accepted, original, "refused acquisition leaked partial intent");
		assertEquals(frees, 0, "refusal must retain the original acquisition");
		assertEquals(session.requests.pending.length, 1);
		await session.requests.recoverAcquisition(session.requests.pending[0]);
		assertEquals(accepted.intent.active, original.intent.active, "acquisition preserves selection");
		assertEquals(preparations, 1);
		assertEquals(submissions, 2);
		assertEquals(frees, 1);
		await session.close();
	});
}

const privatePolicy: RoomPolicy = { visibility: "secret", entry: "invite-only", speaking: "moderated" };
for (const policy of [OPEN_ROOM_POLICY, privatePolicy]) {
	Deno.test(`managed ${policy.visibility} room acquisition preserves reach and waits for commitment`, async () => {
		const accepted = snapshot();
		accepted.intent.directories.push({
			id: "directory",
			access: "access",
			home: true,
			nick: "nick",
			nickAllocation: "exact",
			standing: null,
		});
		const session = viewer({ snapshot: () => Promise.resolve(accepted) });
		let candidate: WorkspaceSnapshot | undefined;
		let args: string[] = [];
		const operation = operationOf("original", {
			originalIntent: () => ["original", 1, "openManagedRoom", args],
			adopted: () => Promise.resolve(false),
			result: () => Promise.resolve({ room: "original-room", control: "original-control" }),
			prepareCreatedRoomAcquisition: (
				_revision: string,
				_mappings: string,
				_releases: string,
				intent: string,
			) => {
				candidate = { revision: accepted.revision, intent: JSON.parse(intent), addresses: [] };
				return Promise.resolve({
					submit: () => Promise.resolve(timedOutOutcome()),
					free() {},
				});
			},
			free() {},
		});
		session.command = (_name, submitted) => {
			args = submitted ?? [];
			return Promise.resolve(operation);
		};
		let refused = false;
		try {
			await session.requests.createRoom("directory", "Room", policy);
		} catch {
			refused = true;
		}
		assert(refused, "unacknowledged acquisition must remain unresolved");
		assertEquals(candidate?.intent.conversations.length, 1);
		const room = candidate?.intent.conversations[0];
		assert(room?.kind === "room", "Creation selects a room");
		assertEquals(room.reconnect, "requested");
		assert(room.access != null && room.source != null, "Membership keeps exact room and initiating source custody");
		assertEquals(room.accepted, undefined);
		assertEquals(room.publicEntry, undefined);
		assertEquals(args.slice(0, 5), [
			"directory",
			"Room",
			policy.visibility,
			policy.entry,
			policy.speaking,
		]);
		assert(args[5].startsWith("~"), "Creation retains its exact inbox destination");
		assertEquals(session.current?.intent.conversations, []);
		assertEquals(accepted.intent.active, null);
		await operation.close();
		await session.close();
	});
}
