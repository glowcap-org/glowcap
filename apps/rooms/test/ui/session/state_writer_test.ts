// Exercise the production presentation owner with managed workspace intent and activity.
/// <reference lib="dom" />
import "../../support/match_media.ts";
import { assert, assertEquals } from "../../support/assert.ts";
import type { ActivityPage } from "../../../web/ui/session/model.ts";
import type { RoomInfo } from "../../../lib/directory_publications.ts";
import type { Presence } from "../../../lib/room/presence.ts";
import { initializeApplication } from "../../support/application.ts";
import { unsentGone, unsentGoneWithAccess } from "../../../lib/text/conversation.ts";
import { ROOM_SENDER } from "../../../lib/generated/protocol_data.ts";

const state = await import("../../../web/ui/state/all.ts");
const { dirId } = await import("../../../web/ui/rust/directory_id.ts");
const { directoryId } = await import("../../../web/ui/rust/application.ts");
const { named } = await import("../../../web/ui/state/joining/intent.ts");
const { conversationTakesFiles } = await import("../../../web/ui/state/chat/conversation.ts");
await initializeApplication();

const { fixture, room, direct } = await import("./state_writer/fixture.ts");
await import("./state_writer/lifetimes.ts");
await import("./state_writer/commits.ts");
await import("./state_writer/notices.ts");
await import("./state_writer/delivery.ts");
await import("./state_writer/catch_up.ts");
await import("./state_writer/direct_readiness.ts");
await import("./state_writer/unsent_draft.ts");

Deno.test("a conversation closed elsewhere says what went with it, and one left from here does not", () => {
	for (const here of [false, true]) {
		const f = fixture();
		try {
			const row = f.selected();
			const { store } = f.tab;
			state.deliver(store, row.key, {
				...state.chatItem(store, "ada", "not sent", true, "failed"),
				unsent: { draft: state.draftFor(store), submitted: { kind: "send" } as never },
			});
			if (here) f.leaves.add(row.persistId);
			f.current.intent.conversations = [];
			f.current.intent.active = null;
			f.apply();
			assertEquals(store.get().convs.has(row.key), false);
			assertEquals(store.get().toasts.map((notice) => notice.text), here ? [] : [unsentGone("#garden")]);
		} finally {
			f.close();
		}
	}
});

Deno.test("access that stops says what went with it once, and a session this page closes does not", () => {
	for (const closing of [false, true]) {
		const f = fixture();
		try {
			const row = f.selected();
			const { store } = f.tab;
			state.deliver(store, row.key, {
				...state.chatItem(store, "ada", "not sent", true, "failed"),
				unsent: { draft: state.draftFor(store), submitted: { kind: "send" } as never },
			});
			f.withdraw(closing ? "closed" : "current");
			f.apply();
			assertEquals(store.get().convs.size, 0);
			assertEquals(store.get().toasts.map((notice) => notice.text), closing ? [] : [unsentGoneWithAccess]);
		} finally {
			f.close();
		}
	}
});

Deno.test("managed occupancy changes visibility and keeps the independent seat live", () => {
	const row = room();
	assert(row.kind === "room", "room fixture");
	row.seat = "seat";
	const f = fixture(row);
	try {
		const before = f.selected();
		assert(before.type === "room", "room projection");
		state.setRoomPolicy(f.tab.store, before.key, {
			visibility: "listed",
			entry: "open",
			speaking: "open",
		});
		state.setRoomMembership(f.tab.store, before.key, { state: "joined" });
		f.projection.activity({
			cursor: "1",
			gap: false,
			event: {
				at: 0,
				target: { kind: "room", id: row.id },
				notice: { kind: "occupancy", listed: false, claimable: true },
			},
		}, false);
		const after = f.selected();
		assert(after.type === "room", "room projection");
		assertEquals(after.policy, { visibility: "secret", entry: "invite-only", speaking: "moderated" });
		assertEquals(after.membership.state, "joined");
		assertEquals(after.key, before.key);
		assertEquals(row.seat, "seat");
	} finally {
		f.close();
	}
});

Deno.test("managed public room retains its publication for bridge facts and repeated entry", () => {
	const row = room();
	assert(row.kind === "room", "room fixture");
	row.publicEntry = { access: "directory-access" };
	row.publication = "bridge-publication";
	const f = fixture(row);
	try {
		const selected = f.selected();
		assert(selected.type === "room", "room projection");
		assertEquals(selected.publicationId, "bridge-publication");
		assertEquals(
			state.existingRoom(f.tab.store.get(), dirId("directory"), "garden")?.persistId,
			row.id,
		);
		f.apply();
		assertEquals(f.selected().key, selected.key);
	} finally {
		f.close();
	}
});

Deno.test("revoking an entrance preserves the independent seat and its displayed lines", () => {
	const row = room();
	if (row.kind !== "room") throw new Error("room");
	row.access = "entry";
	row.seat = "seat";
	const f = fixture(row);
	try {
		const conversation = state.convByPersistId(f.tab.store, row.id)!;
		state.deliver(f.tab.store, conversation.key, state.sysItem(f.tab.store, "retained history"));
		row.access = null;
		f.apply();
		assertEquals(state.convByPersistId(f.tab.store, row.id)?.key, conversation.key);
		assertEquals(state.historyOf(f.tab.store, conversation.key).length, 1);
	} finally {
		f.close();
	}
});

Deno.test("managed connection loss retires live grants while preserving the conversation", () => {
	const original = room();
	assert(original.kind === "room", "fixture supplies a room");
	original.seat = "seat-one";
	original.files = "files-one";
	original.subject = "subject-one";
	original.access = "entrance-one";
	original.reconnect = "requested";
	const f = fixture(original);
	try {
		const before = f.selected();
		state.setRoomMembership(f.tab.store, before.key, { state: "joined" });
		state.deliver(f.tab.store, before.key, state.chatItem(f.tab.store, "bo", "kept history", false));
		f.stage("kept draft");
		delete original.seat;
		delete original.files;
		delete original.subject;
		f.apply();
		const after = f.selected();
		assert(after.type === "room", "room remains selected");
		assertEquals(after.membership.state, "joining", "the session goes back in by itself");
		assertEquals(after.key, before.key);
		assertEquals(after.linkToken, "entrance-one");
		assertEquals([after.grants.has("files"), after.grants.has("subject")], [false, false]);
		assert(conversationTakesFiles(after), "a room being joined again has not refused files");
		assert(!conversationTakesFiles({ ...after, membership: { state: "joined" } }), "a seat without files has");
		assertEquals(state.historyOf(f.tab.store, after.key).length, 1);
		assertEquals(state.draftFor(f.tab.store, after.key).text, "kept draft");
	} finally {
		f.close();
	}
});

Deno.test("managed membership warns once when entering under an ignored name of your own", () => {
	const f = fixture();
	try {
		f.current.intent.directories[0].assignedNick = "Ada";
		f.current.intent.ignored = ["ada"];
		const row = f.current.intent.conversations[0];
		assert(row.kind === "room", "room fixture");
		row.seat = "accepted-seat";
		f.apply();
		const key = f.selected().key;
		f.tab.store.set({ activeKey: null });
		const arrival: ActivityPage = {
			cursor: "1",
			gap: false,
			event: {
				at: 0,
				target: { kind: "room", id: "conversation" },
				notice: { kind: "line", from: ROOM_SENDER, text: "joined" },
			},
		};
		f.projection.activity(arrival, false);
		f.projection.activity({ ...arrival, cursor: "2" }, false);
		assertEquals(state.historyOf(f.tab.store, key).every((item) => item.kind === "sys"), true);
		assertEquals(state.unreadOf(f.tab.store, key).kind, "caught-up");
		const warnings = state.historyOf(f.tab.store, key).filter((item) =>
			item.kind === "sys" && item.text.includes("is on your ignore list")
		);
		assertEquals(warnings.length, 1);
	} finally {
		f.close();
	}
});

Deno.test("managed authority changes preserve selection, history and a newer local draft", () => {
	const f = fixture();
	try {
		const before = f.selected();
		state.deliver(
			f.tab.store,
			before.key,
			state.chatItem(f.tab.store, "bo", "before authority", false),
		);
		f.stage("newer local edit");
		const row = f.current.intent.conversations[0];
		assert(row.kind === "room", "managed projection contract");
		row.access = "exact-room";
		row.moderator = "exact-moderator";
		f.apply();
		const acquired = f.selected();
		assertEquals(acquired.key, before.key);
		assertEquals(state.historyOf(f.tab.store, acquired.key).length, 1);
		assertEquals(state.draftFor(f.tab.store, acquired.key).text, "newer local edit");
		assert(acquired.type === "room", "managed projection contract");
		assertEquals([acquired.linkToken, acquired.stewardToken, acquired.grants.has("steward")], [
			"exact-room",
			"exact-moderator",
			true,
		]);
		row.access = null;
		delete row.moderator;
		f.apply();
		const narrowed = f.selected();
		assert(narrowed.type === "room", "managed projection contract");
		assertEquals([narrowed.linkToken, narrowed.stewardToken, narrowed.grants.has("steward")], [
			undefined,
			undefined,
			false,
		]);
	} finally {
		f.close();
	}
});

Deno.test("a joined room carries the kind of seat its saved row holds", () => {
	const row = room();
	row.inbox = "inbox";
	row.seat = "seat";
	row.seatKind = "observer";
	const f = fixture(row);
	try {
		const watching = f.selected();
		assert(watching.type === "room", "managed projection contract");
		assertEquals([watching.membership.state, watching.membershipKind], ["joined", "observer"]);
		row.inbox = "next-inbox";
		row.seat = "next-seat";
		row.seatKind = "participant";
		f.apply();
		const invited = f.selected();
		assert(invited.type === "room", "managed projection contract");
		assertEquals([invited.membership.state, invited.membershipKind], ["joined", "participant"]);
	} finally {
		f.close();
	}
});

Deno.test("managed direct route replacement cannot inherit the previous peer history", () => {
	const f = fixture(direct());
	try {
		const before = f.selected();
		state.deliver(f.tab.store, before.key, state.chatItem(f.tab.store, "bo", "previous holder", false));
		f.current.intent.conversations[0].access = "route-two";
		f.apply();
		assert(f.selected().key !== before.key, "managed projection contract");
		assertEquals(state.historyOf(f.tab.store, f.selected().key), []);
	} finally {
		f.close();
	}
});

Deno.test("leaving a directory forgets the address the join form offered for it", () => {
	const f = fixture();
	try {
		const { store } = f.tab;
		const [left, kept] = ["127.0.0.1:1234", "127.0.0.1:5678"].map((address) => {
			const id = directoryId(address);
			assert(id != null, "the address names a directory");
			return { id, address };
		});
		const [row] = f.current.intent.directories;
		f.current.intent.conversations = [];
		f.current.intent.active = null;
		f.current.intent.directories = [{ ...row, id: left.id }, { ...row, id: kept.id, home: false }];
		f.apply();
		state.showJoinFor(store, { source: "press", address: named(left.address) });
		state.editJoin(store, { address: left.address, room: "workshop" });
		state.remember(store, { address: left.address });
		f.current.intent.directories = [{ ...row, id: left.id }];
		f.apply();
		assertEquals(store.get().remembered.address, left.address);
		f.current.intent.directories = [];
		f.apply();
		assertEquals(state.answers(store).address.value, "", "typed, named, or remembered");
		assertEquals(state.answers(store).room.value, "workshop", "the room typed beside it stays");
	} finally {
		f.close();
	}
});

Deno.test("managed unchanged intent preserves shared store identities across receipt revisions", () => {
	const f = fixture();
	try {
		const before = f.tab.store.get();
		f.apply();
		const after = f.tab.store.get();
		for (const key of ["convs", "dirs", "drafts", "invites", "archiveShares", "ignored", "remembered"] as const) {
			assert(before[key] === after[key], `unchanged intent replaced ${key}`);
		}
		f.current.intent.directories[0].home = false;
		f.apply();
		assertEquals(f.tab.store.get().homeDirectory, null);
	} finally {
		f.close();
	}
});

Deno.test("managed direct readiness and line activity preserve live state across intent changes", () => {
	const row = direct();
	assert(row.kind === "direct", "direct scenario");
	row.inbox = "installed-callback";
	const f = fixture(row);
	try {
		const before = f.selected();
		assert(before.type === "dm", "managed projection contract");
		f.projection.activity({
			cursor: "ready",
			event: { at: 0, target: { kind: "direct", id: before.persistId }, notice: { kind: "ready" } },
		}, false);
		f.apply();
		const ready = f.selected();
		assert(ready.type === "dm", "managed projection contract");
		assertEquals(ready.line.state, "live");
		f.projection.activity({
			cursor: "line",
			event: {
				at: 0,
				target: { kind: "direct", id: before.persistId },
				notice: { kind: "line", from: ROOM_SENDER, text: "hello", marker: { id: 1, change: "said" } },
			},
		}, false);
		const line = state.historyOf(f.tab.store, before.key).find((item) => item.kind === "chat");
		assertEquals(line?.from, ROOM_SENDER);
		const row = f.current.intent.conversations[0];
		assert(row.kind === "direct", "managed projection contract");
		row.closed = true;
		f.apply();
		const closed = f.selected();
		assert(closed.type === "dm", "managed projection contract");
		assertEquals(closed.line.state, "closed");
	} finally {
		f.close();
	}
});

Deno.test("managed discovery establishes directory liveness and ignores stale publication removal", () => {
	const f = fixture();
	try {
		const id = dirId("directory");
		assertEquals(f.tab.store.get().dirs.get(id)?.session, "connecting");
		const entry: RoomInfo = {
			id: "current",
			name: "garden",
			kind: "foreign",
			count: null,
			origin: "elsewhere",
			proof: "authenticated",
			offers: "participant",
		};
		f.projection.activity({
			cursor: "snapshot",
			event: {
				at: 0,
				target: { kind: "discovery", id },
				notice: { kind: "discoverySnapshot", snapshot: { rooms: [entry], peers: [], omitted: 0 } },
			},
		}, false);
		assertEquals(f.tab.store.get().dirs.get(id)?.session, "connected");
		f.projection.activity({
			cursor: "closed",
			event: {
				at: 0,
				target: { kind: "discovery", id },
				notice: {
					kind: "discoveryChanged",
					event: { kind: "closed", name: entry.name, count: null, entry: { ...entry, id: "old" } },
				},
			},
		}, false);
		assertEquals(f.tab.store.get().dirs.get(id)?.liveRooms.get("garden")?.id, "current");
	} finally {
		f.close();
	}
});

Deno.test("managed state-only room activity updates presence and facts without drawing empty lines", () => {
	const f = fixture();
	try {
		const row = f.selected();
		const event = (presence: Presence): ActivityPage => ({
			cursor: "presence",
			event: {
				at: 0,
				target: { kind: "room" as const, id: row.persistId },
				notice: {
					kind: "line",
					from: "",
					text: "",
					metadata: { presence, facts: { subject: { description: "Bridge subject" }, lineBytes: 512 } },
				},
			},
		});
		f.tab.store.set({ members: new Map([[row.key, new Map([["ada", { online: true, away: "" }]])]]) });
		f.projection.activity(
			event({
				kind: "seat",
				name: "ada",
				state: "connecting",
				nick: "ada_irc",
				network: "Libera",
				badge: "LINKING",
				said: "Linking",
			}),
			false,
		);
		assertEquals(state.membersOf(f.tab.store, row.key).get("ada")?.seat?.state, "connecting");
		assertEquals(state.historyOf(f.tab.store, row.key).length, 0);
		const current = f.selected();
		assert(current.type === "room", "managed projection contract");
		assertEquals([current.subject?.description, current.lineBytes], ["Bridge subject", 512]);
	} finally {
		f.close();
	}
});

Deno.test("managed intent projection preserves an in-progress line edit", () => {
	const f = fixture();
	try {
		const before = state.draftFor(f.tab.store, f.selected().key);
		f.apply();
		assertEquals(state.draftFor(f.tab.store, f.selected().key) === before, true);
		state.startChange(f.tab.store, 42, "editing a posted line");
		const edit = state.draftFor(f.tab.store);
		f.apply();
		assertEquals(state.draftFor(f.tab.store) === edit, true);
	} finally {
		f.close();
	}
});

Deno.test("managed incoming direct lines use this page's notification gate", () => {
	const f = fixture(direct());
	const previous = globalThis.Notification;
	const notifications: string[] = [];
	Object.defineProperty(globalThis, "Notification", {
		configurable: true,
		value: class {
			static permission = "granted";
			constructor(title: string) {
				notifications.push(title);
			}
		},
	});
	try {
		f.tab.store.set({ activeKey: null, notifyOn: true, visible: false });
		f.projection.activity({
			cursor: "earlier",
			event: {
				at: 0,
				target: { kind: "direct", id: "conversation" },
				notice: { kind: "line", text: "said earlier", marker: { id: 3, change: "said" } },
			},
		}, true);
		assertEquals(notifications, [], "a line read after it happened announces nothing");
		f.projection.activity({
			cursor: "notification",
			event: {
				at: 0,
				target: { kind: "direct", id: "conversation" },
				notice: { kind: "line", text: "hello", marker: { id: 1, change: "said" } },
			},
		}, false);
		assertEquals(notifications, ["bo"]);
		f.tab.store.set({ ignored: new Set(["bo"]) });
		f.projection.activity({
			cursor: "silenced",
			event: {
				at: 0,
				target: { kind: "direct", id: "conversation" },
				notice: { kind: "line", text: "silenced", marker: { id: 2, change: "said" } },
			},
		}, false);
		assertEquals(notifications, ["bo"]);
	} finally {
		Object.defineProperty(globalThis, "Notification", { configurable: true, value: previous });
		f.tab.store.set({ notifyOn: false, visible: true });
		f.close();
	}
});

Deno.test("managed active selection preserves this tab's directory view and draft", () => {
	const f = fixture();
	try {
		const view = state.ensureDirectory(f.tab.store, dirId("directory"));
		state.switchTo(f.tab.store, view.key);
		state.setDraft(f.tab.store, "/help");
		f.current.intent.active = null;
		f.apply();
		assertEquals(state.activeConv(f.tab.store)?.key, view.key);
		assertEquals(state.draftFor(f.tab.store).text, "/help");
		assertEquals(f.current.intent.conversations.length, 1);
	} finally {
		f.close();
	}
});

Deno.test("managed invitation and archive offers retire when removed from intent", () => {
	const f = fixture();
	try {
		f.current.intent.invitations.push({
			id: "invite",
			directory: "directory",
			label: "plans",
			from: "bo",
			authority: { role: "offer", key: "exact-offer" },
		});
		f.current.intent.archiveShares = [{
			id: "history",
			channel: "conversation",
			directory: "directory",
			source: "source",
			from: "bo",
			kind: "room",
			conversation: "garden",
			access: "exact-history",
			durable: false,
		}];
		f.apply();
		assertEquals(f.tab.store.get().invites.map((row) => [row.id, row.label]), [["invite", "plans"]]);
		assertEquals(f.tab.store.get().archiveShares.map((row) => [row.id, row.custody]), [["history", "live"]]);
		f.current.intent.invitations = [];
		f.current.intent.archiveShares = [];
		f.apply();
		assertEquals(f.tab.store.get().invites, []);
		assertEquals(f.tab.store.get().archiveShares, []);
	} finally {
		f.close();
	}
});

Deno.test("managed direct activity isolates same-named peers in different directories", () => {
	const f = fixture(direct());
	try {
		f.current.intent.directories.push({ ...f.current.intent.directories[0], id: "elsewhere", home: false });
		f.current.intent.conversations.push({
			...direct(),
			id: "other",
			directory: "elsewhere",
			inbox: "other-callback",
		});
		f.apply();
		const other = state.convByPersistId(f.tab.store, "other")!;
		const first = f.selected();
		for (const [id, text] of [["conversation", "first"], ["other", "second"]]) {
			f.projection.activity({
				cursor: id,
				event: {
					at: 0,
					target: { kind: "direct", id },
					notice: { kind: "line", text, marker: { id: 1, change: "said" } },
				},
			}, false);
		}
		assertEquals(
			state.historyOf(f.tab.store, first.key).filter((item) => item.kind === "chat").map((item) => item.text),
			["first"],
		);
		assertEquals(
			state.historyOf(f.tab.store, other.key).filter((item) => item.kind === "chat").map((item) => item.text),
			["second"],
		);
		f.projection.activity({
			cursor: "ended",
			event: {
				at: 0,
				target: { kind: "direct", id: "conversation" },
				notice: { kind: "ended", reason: "peer retired" },
			},
		}, false);
		const closed = state.getConv(f.tab.store, first.key);
		assertEquals(closed?.type === "dm" ? closed.line.state : null, "closed");
		const live = state.getConv(f.tab.store, other.key);
		assertEquals(live?.type === "dm" ? live.line.state : null, "live");
	} finally {
		f.close();
	}
});

Deno.test("managed recovery pending changes project without a workspace revision", () => {
	const f = fixture();
	try {
		f.pending.push("original-command");
		f.acquisitions.push("original-acquisition");
		f.projection.apply();
		assertEquals(f.tab.store.get().sessionEffects, ["original-command", "original-acquisition"]);
		const unchanged = f.tab.store.get().sessionEffects;
		f.projection.apply();
		assertEquals(f.tab.store.get().sessionEffects === unchanged, true);
		f.pending.splice(0);
		f.acquisitions.splice(0);
		f.projection.apply();
		assertEquals(f.tab.store.get().sessionEffects, []);
	} finally {
		f.close();
	}
});

Deno.test("a room thread's kept draft reaches its composer, and one let go elsewhere empties there", () => {
	const word = "0123456789abcdef0123456789abcdef";
	const f = fixture({ ...room(), threadDrafts: [{ word, draft: "in the thread" }] });
	try {
		const key = state.draftKey(f.selected().key, word);
		assertEquals(state.draftFor(f.tab.store, key).text, "in the thread");
		const row = f.current.intent.conversations[0];
		if (row.kind === "room") row.threadDrafts = undefined;
		f.apply();
		assertEquals(state.draftFor(f.tab.store, key).text, "");
	} finally {
		f.close();
	}
});
