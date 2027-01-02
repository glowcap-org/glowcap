// Live registration and entrance lifetimes do not replace a conversation.
import { displayAccess, type UseView } from "../../../../web/ui/state/access.ts";
import { dirId } from "../../../../web/ui/rust/directory_id.ts";
import { RoomsError } from "../../../../lib/error_codes.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import * as state from "../../../../web/ui/state/all.ts";
import { roomIssue, type RoomSeat } from "../../../../web/ui/state/chat/conversation.ts";
import type { RoomMemberState } from "../../../../lib/room/presence.ts";
import { direct, fixture, room } from "./fixture.ts";
import { keepRefusedJoin, rememberJoinRefusal } from "../../../../web/ui/state/joining/refused_joins.ts";

for (const target of [room, direct]) {
	for (const saved of [false, true]) {
		Deno.test(`explicit ${target().kind} selection leaves directory view, saved selection: ${saved}`, () => {
			const f = fixture();
			try {
				const view = state.ensureDirectory(f.tab.store, dirId("directory"));
				state.switchTo(f.tab.store, view.key);
				state.setDraft(f.tab.store, "/help");
				const row = { ...target(), id: "new-conversation" };
				f.current.intent.conversations.push(row);
				if (saved) f.current.intent.active = row.id;
				f.apply();
				assertEquals(state.activeConv(f.tab.store)?.key, view.key);
				f.navigation.choice = { id: row.id, operation: "first-choice" };
				f.projection.apply();
				assertEquals(f.selected().persistId, row.id);
				assertEquals(state.draftFor(f.tab.store, view.key).text, "/help");
				// A pending selection save must not undo a subsequent directory choice.
				state.switchTo(f.tab.store, view.key);
				f.apply();
				assertEquals(state.activeConv(f.tab.store)?.key, view.key);
				// Choosing the same room again is a new gesture, even while its
				// earlier selection receipt still waits for acknowledgment.
				f.navigation.choice = { id: row.id, operation: "next-choice" };
				f.projection.apply();
				assertEquals(f.selected().persistId, row.id);
			} finally {
				f.close();
			}
		});
	}
}

for (const retirement of ["notice", "snapshot", "replacement"] as const) {
	Deno.test(`managed room line numbers retire with membership: ${retirement}`, () => {
		const row = room();
		assert(row.kind === "room", "room fixture");
		row.seat = "original-seat";
		row.inbox = "original-inbox";
		const f = fixture(row);
		const line = (text: string, change: "said" | "edited" = "said") =>
			f.projection.activity({
				cursor: text,
				gap: false,
				event: {
					at: 0,
					target: { kind: "room", id: row.id },
					notice: { kind: "line", from: "bo", text, marker: { id: 1, change } },
				},
			}, false);
		try {
			line("old generation");
			const key = f.selected().key;
			const original = state.historyOf(f.tab.store, key).find((item) => item.kind === "chat")!;
			state.updateItem(f.tab.store, key, original.id, { held: true });
			state.setDraft(f.tab.store, "half written");
			state.startChange(f.tab.store, original.id, "old generation");
			state.setDraft(f.tab.store, "unfinished edit");
			if (retirement === "notice") {
				f.projection.activity({
					cursor: "ended",
					gap: false,
					event: { at: 0, target: { kind: "room", id: row.id }, notice: { kind: "ended" } },
				}, false);
			} else if (retirement === "snapshot") {
				delete row.seat;
				f.apply();
			}
			row.seat = "replacement-seat";
			row.inbox = "replacement-inbox";
			f.apply();
			assertEquals(state.draftFor(f.tab.store, key).changing, undefined);
			assertEquals(state.draftFor(f.tab.store, key).text, "unfinished edit");
			f.apply();
			assertEquals(state.draftFor(f.tab.store, key).text, "unfinished edit", "a later snapshot keeps it");
			assertEquals(state.draftAfter(state.draftFor(f.tab.store, key)).text, "half written");
			const retired = state.historyOf(f.tab.store, key).find((item) => item.id === original.id);
			assertEquals(retired?.kind === "chat" && retired.held, false);
			line("new generation");
			line("new generation edited", "edited");
			const lines = state.historyOf(f.tab.store, f.selected().key).filter((item) => item.kind === "chat");
			assertEquals(lines.map((item) => [item.text, item.lineId]), [
				["old generation", undefined],
				["new generation edited", 1],
			]);
		} finally {
			f.close();
		}
	});
}

Deno.test("directory registration retirement reports only its own outage and restoration", () => {
	const f = fixture();
	try {
		const home = f.current.intent.directories[0];
		home.name = "home-registration";
		home.assignedNick = "ada";
		f.current.intent.directories.push({ ...home, id: "elsewhere", home: false, name: "other-registration" });
		f.apply();
		const id = dirId(home.id);
		const other = dirId("elsewhere");
		assertEquals(f.tab.store.get().dirs.get(id)?.session, "connected");
		delete home.name;
		delete home.assignedNick;
		f.apply();
		assertEquals(f.tab.store.get().dirs.get(id)?.session, "reconnecting");
		assert(f.tab.store.get().dirs.get(id)?.statusText !== "", "retirement must remain visible");
		assertEquals(f.tab.store.get().dirs.get(other)?.session, "connected");
		delete f.current.intent.directories[1].name;
		delete f.current.intent.directories[1].assignedNick;
		f.apply();
		state.patchDir(f.tab.store, other, {
			session: "disconnected",
			statusText: "Other directory unavailable",
		});
		home.name = "restored-registration";
		home.assignedNick = "ada";
		f.apply();
		assertEquals(f.tab.store.get().dirs.get(id)?.session, "connected");
		assertEquals(f.tab.store.get().dirs.get(id)?.statusText, "");
		assertEquals(f.tab.store.get().dirs.get(other)?.session, "disconnected");
		assertEquals(f.tab.store.get().dirs.get(other)?.statusText, "Other directory unavailable");
	} finally {
		f.close();
	}
});

Deno.test("saving a public room entrance preserves its identity through worker replacement", () => {
	const row = room();
	assert(row.kind === "room", "room fixture");
	row.publicEntry = { access: "directory-access" };
	row.publication = "exact-bridge-generation";
	row.seat = "original-seat";
	const f = fixture(row);
	try {
		const before = f.selected();
		state.setRoomMembership(f.tab.store, before.key, { state: "joined" });
		state.deliver(f.tab.store, before.key, state.sysItem(f.tab.store, "kept line"));
		f.stage("kept draft");
		state.openConversationCard(f.tab.store);
		row.access = "exact-saved-link";
		delete row.publicEntry;
		f.apply();
		delete row.seat;
		f.apply();
		row.seat = "replacement-seat";
		f.apply();
		const after = f.selected();
		assert(after.type === "room", "room projection");
		assertEquals([after.key, after.publicationId, after.linkToken], [before.key, row.publication, row.access]);
		assertEquals(f.tab.store.get().convs.size, 1);
		assertEquals(state.historyOf(f.tab.store, after.key).length, 1);
		assertEquals(state.draftFor(f.tab.store, after.key).text, "kept draft");
		assert(state.inFront(f.tab.store.get().layers, "conversation"), "the card did not open");
	} finally {
		f.close();
	}
});

Deno.test("choosing a different directory nickname does not report an outage", () => {
	const f = fixture();
	try {
		const row = f.current.intent.directories[0];
		row.name = "original-registration";
		row.assignedNick = "ada";
		f.apply();
		row.nick = "bo";
		delete row.name;
		delete row.assignedNick;
		f.apply();
		const view = f.tab.store.get().dirs.get(dirId(row.id));
		assertEquals(view?.requestedNick, "bo");
		assertEquals(view?.session, "connected");
		assertEquals(view?.statusText, "");
	} finally {
		f.close();
	}
});

for (const change of ["kind", "directory", "name", "publication", "unpublish"] as const) {
	Deno.test(`managed ${change} preserves only the same persistent conversation`, () => {
		const f = fixture();
		try {
			const before = f.selected();
			state.deliver(
				f.tab.store,
				before.key,
				state.chatItem(f.tab.store, "bo", "old identity", false),
			);
			f.stage("old recipient draft");
			const row = f.current.intent.conversations[0];
			assert(row.kind === "room", "managed projection contract");
			if (change === "kind") f.current.intent.conversations = [direct()];
			if (change === "name") row.name = "renamed room";
			if (change === "unpublish") {
				delete row.publication;
				delete row.publicEntry;
			}
			if (change === "publication") {
				row.publicEntry = { access: "directory-access" };
				row.publication = "another-publication";
			}
			if (change === "directory") {
				row.directory = "another-directory";
				f.current.intent.directories.push({
					...f.current.intent.directories[0],
					id: row.directory,
					home: false,
				});
			}
			f.apply();
			const after = f.selected();
			assertEquals(after.persistId, before.persistId);
			if (change === "kind" || change === "directory") {
				assertEquals(state.historyOf(f.tab.store, after.key), []);
				assertEquals(
					state.draftFor(f.tab.store, after.key).text,
					f.current.intent.conversations[0].draft,
				);
			} else {
				assertEquals(state.historyOf(f.tab.store, after.key).length, 1);
				assertEquals(after.key, before.key);
				assertEquals(state.draftFor(f.tab.store, after.key).text, "old recipient draft");
			}
		} finally {
			f.close();
		}
	});
}

Deno.test("room traffic cannot enable the composer before the accepted seat, and late installation restores it", () => {
	const row = room();
	assert(row.kind === "room", "room fixture");
	row.inbox = "joining-inbox";
	const f = fixture(row);
	try {
		f.projection.activity({
			cursor: "early",
			event: {
				at: 0,
				target: { kind: "room", id: row.id },
				notice: { kind: "line", from: "bo", text: "already here" },
			},
		}, false);
		assertEquals(
			(f.selected() as import("../../../../web/ui/state/chat/conversation.ts").RoomConv).membership.state ===
				"joined",
			false,
		);
		f.apply();
		row.seat = "accepted-seat";
		f.apply();
		assertEquals(
			(f.selected() as import("../../../../web/ui/state/chat/conversation.ts").RoomConv).membership.state,
			"joined",
		);
		f.projection.activity({
			cursor: "ended",
			event: {
				at: 0,
				target: { kind: "room", id: row.id },
				notice: { kind: "ended" },
			},
		}, false);
		f.apply();
		assertEquals(
			(f.selected() as import("../../../../web/ui/state/chat/conversation.ts").RoomConv).membership.state,
			"unavailable",
		);
		row.inbox = "replacement-inbox";
		row.seat = "replacement-seat";
		f.apply();
		assertEquals(
			(f.selected() as import("../../../../web/ui/state/chat/conversation.ts").RoomConv).membership.state,
			"joined",
		);
	} finally {
		f.close();
	}
});

Deno.test("a replacement callback waits for its own seat without discarding retained authority", () => {
	const row = room();
	row.seat = "retained-seat";
	row.inbox = "initial-inbox";
	const f = fixture(row);
	try {
		const membership = () => {
			const current = f.selected();
			assert(current.type === "room", "room remains selected");
			return current.membership.state;
		};
		assertEquals(membership(), "joined");
		row.inbox = "replacement-inbox";
		f.apply();
		assertEquals(membership(), "unavailable");
		assertEquals(row.seat, "retained-seat");
		f.apply();
		assertEquals(membership(), "unavailable");
		f.projection.activity({
			cursor: "early-line",
			gap: false,
			event: {
				at: 0,
				target: { kind: "room", id: row.id },
				notice: { kind: "line", from: "bo", text: "before seat adoption" },
			},
		}, false);
		assertEquals(membership(), "unavailable");
		row.seat = "replacement-seat";
		f.apply();
		assertEquals(membership(), "joined");
	} finally {
		f.close();
	}
});

for (
	const [caughtUp, seat, reconnect, stays, membership] of [
		[true, "new-seat", "manual", "stays", "joined"],
		[false, "new-seat", "manual", "stays", "joined"],
		[true, "old-seat", "manual", "goes", "unavailable"],
		// Joining a watched room, and watching a joined one, change the seat in place.
		[true, "old-seat", "requested", "stays", "joining"],
		[false, "old-seat", "watching", "stays", "joining"],
	] as const
) {
	Deno.test(`a roster ahead of a snapshot holding the ${seat} ${stays}, ${reconnect}, caught up: ${caughtUp}`, () => {
		const row = room();
		assert(row.kind === "room", "room fixture");
		row.reconnect = reconnect;
		row.seat = "old-seat";
		row.inbox = "old-inbox";
		const f = fixture(row);
		try {
			f.projection.activity({
				cursor: "1",
				event: {
					at: 1,
					target: { kind: "room", id: row.id },
					notice: {
						kind: "line",
						from: "bo",
						text: "",
						metadata: { presence: { kind: "roster", names: ["bo", "cy"] } },
					},
				},
			}, !caughtUp);
			row.seat = seat;
			row.inbox = "new-inbox";
			f.apply();
			f.projection.activity({ cursor: "2" }, false);
			const joined = f.selected();
			assert(joined.type === "room", "room remains selected");
			assertEquals(joined.membership.state, membership);
			const names = [...f.tab.store.get().members.get(joined.key)?.keys() ?? []];
			assertEquals(names, stays === "stays" ? ["bo", "cy"] : []);
		} finally {
			f.close();
		}
	});
}

Deno.test("an ended room membership empties its roster and says why", () => {
	const row = room();
	assert(row.kind === "room", "room fixture");
	// The saved row still asks to be in the room, and nobody goes back in by it.
	row.reconnect = "requested";
	row.seat = "accepted-seat";
	row.inbox = "accepted-inbox";
	const f = fixture(row);
	try {
		const key = f.selected().key;
		f.tab.store.set({ members: new Map([[key, new Map([["bo", { online: true, away: "" }]])]]) });
		f.projection.activity({
			cursor: "closed",
			event: {
				at: 0,
				target: { kind: "room", id: row.id },
				notice: { kind: "ended", reason: "room-retired: An operator removed this room." },
			},
		}, false);
		f.apply();
		const ended = f.selected();
		assert(ended.type === "room", "room remains selected");
		assertEquals(ended.membership.state, "unavailable");
		assertEquals(roomIssue(ended), "An operator removed this room.");
		assertEquals(f.tab.store.get().members.has(key), false);
	} finally {
		f.close();
	}
});

Deno.test("words left when their line goes stand over a draft another tab wrote", () => {
	const row = room();
	assert(row.kind === "room", "room fixture");
	row.seat = "original-seat";
	row.draft = "";
	const f = fixture(row);
	const { store } = f.tab;
	const { key } = f.selected();
	try {
		state.startChange(store, 42, "said earlier");
		state.setDraft(store, "said better");
		row.draft = "from another tab";
		delete row.seat;
		f.apply();
		f.apply();
		assertEquals(state.draftFor(store, key).text, "said better");
		state.resumeDraft(store, key);
		f.apply();
		assertEquals(state.draftFor(store, key).text, "from another tab");
	} finally {
		f.close();
	}
});

Deno.test("a command stays when the change under it lands with no draft below", () => {
	const row = room();
	row.draft = "";
	const f = fixture(row);
	const { store } = f.tab;
	const { key } = f.selected();
	try {
		state.startChange(store, 42, "said earlier");
		state.setDraft(store, "said better");
		const change = state.draftFor(store, key);
		state.startCommand(store, "/subject -", key);
		state.finishChange(store, key, change);
		f.apply();
		assertEquals(state.draftFor(store, key).text, "/subject -");
	} finally {
		f.close();
	}
});

Deno.test("a room another tab got into says nothing of the refusal it met here", async () => {
	const row = room();
	assert(row.kind === "room", "room fixture");
	const f = fixture(row);
	const { store } = f.tab;
	f.current.intent.conversations = [];
	f.apply();
	try {
		for (const scope of ["join", "room-join"]) {
			const refusal = new RoomsError("rate-limited", `retry-after-ms=1; scope=${scope}; owner=directory`);
			rememberJoinRefusal(store, row.directory, row.name, refusal, null);
		}
		const standing = () => [store.get().actionRefusals.size, store.get().refusedJoins.size];
		assertEquals(standing(), [2, 1]);
		await new Promise((resolve) => setTimeout(resolve, 5));
		row.seat = "seat-from-another-tab";
		f.current.intent.conversations = [row];
		f.apply();
		assertEquals(standing(), [0, 0]);
	} finally {
		f.close();
	}
});

for (const withdrawn of [false, true]) {
	Deno.test(`a refused join ${withdrawn ? "goes with access taken away" : "waits out paused access"}`, () => {
		const f = fixture();
		const { store } = f.tab;
		try {
			keepRefusedJoin(store, { directory: "directory", room: "garden", asked: null, text: "refused" });
			f.withdraw("unavailable", withdrawn);
			assertEquals(store.get().refusedJoins.size, withdrawn ? 0 : 1);
		} finally {
			f.close();
		}
	});
}

for (const left of ["room", "directory", "cancelled room"] as const) {
	Deno.test(`a ${left} gone from the session ${left === "cancelled room" ? "keeps" : "forgets"} its refused join`, () => {
		const f = fixture();
		const { store } = f.tab;
		const { intent } = f.current;
		const refuse = (directory: string, name: string) =>
			keepRefusedJoin(store, { directory, room: name, asked: null, text: "refused" });
		try {
			intent.directories.push({ ...intent.directories[0], id: "elsewhere", home: false });
			f.apply();
			refuse("directory", "garden");
			refuse("elsewhere", "plans");
			refuse("unheld", "atlas");
			if (left === "directory") intent.directories.pop();
			else if (left === "room") intent.conversations.length = 0;
			else f.cancelledEffects.push("conversation");
			f.apply();
			const rooms = [...store.get().refusedJoins.values()].map((join) => join.room);
			assertEquals(
				rooms,
				left === "room"
					? ["plans", "atlas"]
					: left === "directory"
					? ["garden", "atlas"]
					: ["garden", "plans", "atlas"],
			);
		} finally {
			f.close();
		}
	});
}

Deno.test("a room with no seat is on its way in only while its row asks for that", () => {
	const row = room();
	assert(row.kind === "room", "room fixture");
	delete row.seat;
	row.reconnect = "manual";
	const f = fixture(row);
	try {
		const { store } = f.tab;
		const place = () => {
			const shown = f.selected();
			assert(shown.type === "room", "room remains selected");
			return state.roomPlace(store.get(), shown);
		};
		assertEquals(place(), "join", "nothing is under way after a reload");
		row.reconnect = "requested";
		f.apply();
		assertEquals(place(), "joining");
		state.setRoomMembership(store, f.selected().key, {
			state: "unavailable",
			issue: "Try later.",
			stopped: "x",
		});
		f.apply();
		assertEquals(place(), "retry", "a snapshot leaves a join that stopped to its reader");
		row.reconnect = "manual";
		f.apply();
		assertEquals(place(), "join", "a row that no longer asks has no join to retry");
	} finally {
		f.close();
	}
});

Deno.test("a reader is out of a room, watches it, reads it, is off its network, or posts in it", () => {
	const f = fixture();
	try {
		const { store } = f.tab;
		const held = f.selected();
		assert(held.type === "room", "managed projection contract");
		const you = state.dirNick(store, held.dir);
		const place = (room: Partial<typeof held>, seat?: "rooms") =>
			state.roomPlace({
				dirs: store.get().dirs,
				members: new Map([[
					held.key,
					new Map([[you, { online: true, seat: seat && { state: seat } } as RoomMemberState]]),
				]]),
			}, { ...held, membership: { state: "joined" }, membershipKind: "participant", ...room });
		assertEquals([
			place({}),
			place({}, "rooms"),
			place({ membershipKind: "observer" }, "rooms"),
			place({ membership: { state: "joined", seat: { watching: true } as RoomSeat } }, "rooms"),
			place({ membership: { state: "joining" } }),
			place({ membership: { state: "unavailable", issue: "" }, membershipKind: "observer" }),
		], ["posts", "unlinked", "reads", "watching", "joining", "join"]);
	} finally {
		f.close();
	}
});

Deno.test("replaying an unchanged session does not notify the page", () => {
	const f = fixture();
	try {
		const { store } = f.tab;
		let updates = 0;
		const stop = store.subscribe(() => updates++);
		f.projection.apply();
		f.projection.apply();
		stop();
		assertEquals(updates, 0);
	} finally {
		f.close();
	}
});

Deno.test("the page borrows no session confirmation or permission array", () => {
	const source = {
		status: "active" as const,
		effective: { permissions: ["observeWorkspace" as const], extra: "private" },
		extra: "private",
	};
	const access = displayAccess({ status: "outOfScope" }, source);
	assertEquals(access, { status: "active", effective: { permissions: ["observeWorkspace"] } });
	assert(access === displayAccess(access, source), "equivalent access woke the page");
	source.effective.permissions.length = 0;
	assertEquals(access.effective?.permissions, ["observeWorkspace"]);
	assertEquals(displayAccess(access, source).effective?.permissions, []);
	for (const status of ["paused", "revoked", "outOfScope"] as const) {
		const inactive: UseView = { ...access, status };
		assertEquals(displayAccess(access, inactive), { status });
	}
});

Deno.test("a withdrawn session clears invitations, archive offers and personal standing", () => {
	const f = fixture();
	try {
		const { store } = f.tab;
		f.current.intent.invitations.push({
			id: "invite",
			directory: "directory",
			label: "plans",
			from: "bo",
			authority: { role: "offer", key: "offer" },
		});
		f.current.intent.archiveShares = [{
			id: "history",
			channel: "conversation",
			directory: "directory",
			source: "source",
			from: "bo",
			kind: "room",
			conversation: "garden",
			access: "history",
			durable: false,
		}];
		f.current.intent.ignored = ["bo"];
		f.current.intent.standing = "away";
		f.apply();
		const details = () => [
			store.get().invites.length,
			store.get().archiveShares.length,
			store.get().ignored.size,
			store.get().standing,
		];
		assertEquals(details(), [1, 1, 1, "away"]);
		f.withdraw("unavailable", true);
		assertEquals(details(), [0, 0, 0, ""]);
	} finally {
		f.close();
	}
});
