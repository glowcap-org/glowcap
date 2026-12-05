// A page that attaches to a session with history reads what already happened.
// It learns the outcome and draws nothing that was only true at the time.
import { assertEquals } from "../../assert.ts";
import type { ActivityEvent, ActivityPage } from "../../../web/ui/session/managed/model.ts";
import type { Presence } from "../../../lib/room/presence.ts";
import { ROOM_SENDER } from "../../../lib/protocol_data.ts";
import * as store from "../../../web/ui/store.ts";
import { direct, fixture, room } from "./fixture.ts";

function presence(at: number, text: string, change: Presence, grouped = true): ActivityPage {
	return {
		cursor: String(at),
		event: {
			at,
			target: { kind: "room", id: room().id },
			notice: {
				kind: "line",
				from: ROOM_SENDER,
				text,
				metadata: { presence: change, presenceMoment: grouped ? true : undefined },
			},
		},
	};
}
function narrated(f: ReturnType<typeof fixture>, key = f.selected().key): [string, number][] {
	return store.historyOf(f.page.projection, key).filter((item) => item.kind === "sys").map((
		item,
	) => [item.text, item.at]);
}

Deno.test("retained offline names rebuild the roster without narrating a departure", () => {
	const f = fixture();
	try {
		const key = f.selected().key;
		f.projection.activity(presence(10_000, "", { kind: "offline", names: ["bo"] }), true);
		f.projection.activity({ cursor: "10000" }, false);
		assertEquals([...store.membersOf(f.page.projection, key)], [["bo", { online: false, away: "" }]]);
		assertEquals(narrated(f), []);
		f.projection.activity(presence(11_000, "cy went offline", { kind: "offline", names: ["cy"] }), false);
		assertEquals(narrated(f), [["cy went offline.", 11_000]]);
		f.projection.activity(presence(21_000, "bo joined", { kind: "join", name: "bo" }), false);
		assertEquals(narrated(f), [["cy went offline.", 11_000], ["bo came online.", 21_000]]);
	} finally {
		f.close();
	}
});

Deno.test("a returning nickname keeps its online notice when its spelling changes", () => {
	for (const replayed of [false, true]) {
		const f = fixture();
		try {
			f.projection.activity(presence(1, "Bob went offline", { kind: "offline", names: ["Bob"] }), replayed);
			f.projection.activity(presence(6000, "", { kind: "leave", name: "Bob" }), replayed);
			f.projection.activity(presence(6001, "bob joined", { kind: "join", name: "bob" }), replayed);
			f.projection.activity({ cursor: "6001" }, false);
			assertEquals(narrated(f), [["Bob went offline.", 1], ["bob came online.", 6001]]);
			assertEquals([...store.membersOf(f.page.projection, f.selected().key).keys()], ["bob"]);
		} finally {
			f.close();
		}
	}
});

Deno.test("a seated member can change to an offline nickname with a different spelling", () => {
	const f = fixture();
	try {
		const key = f.selected().key;
		f.projection.activity(presence(0, "Cy is here", { kind: "roster", names: ["Cy"] }), true);
		f.projection.activity(presence(1, "Bob went offline", { kind: "offline", names: ["Bob"] }), true);
		f.projection.activity(presence(6000, "", { kind: "leave", name: "Bob" }), true);
		f.projection.activity(presence(6001, "Cy left", { kind: "leave", name: "Cy" }), false);
		f.projection.activity(presence(6002, "bob joined", { kind: "join", name: "bob" }), false);
		assertEquals(narrated(f), [["Cy is here", 0], ["Bob went offline.", 1], ["bob came online. Cy left.", 6001]]);
		assertEquals([...store.membersOf(f.page.projection, key).keys()], ["bob"]);
	} finally {
		f.close();
	}
});

Deno.test("a forgotten spelling alone is not evidence that a nickname returned", () => {
	const afterRemoval: ActivityPage[] = [
		presence(6001, "Ada went offline", { kind: "offline", names: ["Ada"] }),
		{ cursor: "6001", gap: true },
	];
	for (const split of afterRemoval) {
		const f = fixture();
		try {
			f.projection.activity(presence(1, "Bob went offline", { kind: "offline", names: ["Bob"] }), false);
			f.projection.activity(presence(6000, "", { kind: "leave", name: "Bob" }), false);
			f.projection.activity(split, false);
			f.projection.activity(presence(6002, "bob joined", { kind: "join", name: "bob" }), false);
			assertEquals(narrated(f).at(-1)?.[0].startsWith("bob joined."), true);
		} finally {
			f.close();
		}
	}
});

Deno.test("a live presence row leaves the replayed notice quiet", () => {
	const f = fixture();
	try {
		f.projection.activity(presence(1000, "Ada went offline", { kind: "offline", names: ["Ada"] }), true);
		f.projection.activity(presence(1001, "Bo went offline", { kind: "offline", names: ["Bo"] }), false);
		const rows = store.historyOf(f.page.projection, f.selected().key)
			.flatMap((item) => item.kind === "sys" ? [[item.text, item.presence?.replayed]] : []);
		assertEquals(rows, [["Ada went offline.", true], ["Bo went offline.", false]]);
	} finally {
		f.close();
	}
});

Deno.test("a presence moment ends at an intervening line", () => {
	const f = fixture();
	try {
		const key = f.selected().key;
		const target = { kind: "room", id: room().id } satisfies ActivityEvent["target"];
		f.projection.activity(presence(1, "bo joined", { kind: "join", name: "bo" }), true);
		f.projection.activity({
			cursor: "2",
			event: {
				at: 2,
				target,
				notice: { kind: "line", from: "bo", text: "hello", marker: { id: 1, change: "said" } },
			},
		}, true);
		f.projection.activity(presence(3, "cy joined", { kind: "join", name: "cy" }), true);
		f.projection.activity({
			cursor: "4",
			event: { at: 4, target, notice: { kind: "line", from: ROOM_SENDER, text: "The steward removed cy." } },
		}, true);
		f.projection.activity(presence(5, "cy left", { kind: "leave", name: "cy" }), true);
		assertEquals(
			store.historyOf(f.page.projection, key).map((item) =>
				item.kind === "chat" || item.kind === "sys" ? item.text : null
			),
			[
				"bo joined.",
				"hello",
				"cy joined.",
				"The steward removed cy.",
				"cy left.",
			],
		);
	} finally {
		f.close();
	}
});

Deno.test("a thread reply stays in the thread without splitting the main log’s presence moment", () => {
	const f = fixture();
	try {
		const place = `in:${"a".repeat(32)}`;
		f.projection.activity(presence(1, "bo joined", { kind: "join", name: "bo" }), false);
		f.projection.activity({
			cursor: "2",
			event: {
				at: 2,
				target: { kind: "room", id: room().id },
				notice: { kind: "line", from: "bo", text: "thread reply", marker: { id: 1, change: "said" }, place },
			},
		}, false);
		f.projection.activity(presence(3, "cy joined", { kind: "join", name: "cy" }), false);
		assertEquals(narrated(f), [["bo and cy joined.", 1]]);
		const reply = store.historyOf(f.page.projection, f.selected().key).find((item) => item.kind === "chat");
		assertEquals(reply?.kind === "chat" ? reply.place : null, { kind: "in", word: "a".repeat(32) });
	} finally {
		f.close();
	}
});

Deno.test("an accepted send separates presence even when it updates an earlier bubble", () => {
	const f = fixture();
	try {
		const projection = f.page.projection;
		const key = f.selected().key;
		const optimistic = store.chatItem(projection, "ada", "hello", true, "unconfirmed");
		store.deliver(projection, key, { ...optimistic, operation: "send", awaitingReceipt: true });
		f.projection.activity(presence(1, "bo went offline", { kind: "offline", names: ["bo"] }), false);
		f.projection.activity({
			cursor: "2",
			event: {
				at: 2,
				target: { kind: "room", id: room().id },
				notice: {
					kind: "line",
					from: "ada",
					text: "hello",
					marker: { id: 1, change: "said" },
					metadata: { operation: "send" },
				},
			},
		}, false);
		f.projection.activity(presence(3, "cy went offline", { kind: "offline", names: ["cy"] }), false);
		const chat = store.historyOf(projection, key).filter((item) => item.kind === "chat");
		assertEquals(chat.map((item) => [item.id, item.lineId]), [[optimistic.id, 1]]);
		assertEquals(narrated(f), [["bo went offline.", 1], ["cy went offline.", 3]]);
	} finally {
		f.close();
	}
});

Deno.test("an unsettled send does not split a presence moment", () => {
	const live = fixture();
	const replay = fixture();
	try {
		const projection = live.page.projection;
		const key = live.selected().key;
		const first = presence(1, "bo went offline", { kind: "offline", names: ["bo"] });
		const second = presence(3, "cy went offline", { kind: "offline", names: ["cy"] });
		live.projection.activity(first, false);
		store.deliver(projection, key, store.chatItem(projection, "ada", "hello", true, "sending"));
		live.projection.activity(second, false);
		replay.projection.activity(first, true);
		replay.projection.activity(second, true);
		assertEquals(narrated(live), narrated(replay));
		assertEquals(narrated(live), [["bo and cy went offline.", 1]]);
	} finally {
		live.close();
		replay.close();
	}
});

Deno.test("a membership that ended closes its presence moment before another seat joins", () => {
	const f = fixture();
	try {
		const target = { kind: "room", id: room().id } satisfies ActivityEvent["target"];
		f.projection.activity(presence(1, "bo went offline", { kind: "offline", names: ["bo"] }), false);
		f.projection.activity({ cursor: "2", event: { at: 2, target, notice: { kind: "ended" } } }, false);
		f.projection.activity(presence(3, "ada joined", { kind: "join", name: "ada" }), false);
		assertEquals(narrated(f), [["bo went offline.", 1], ["ada joined.", 3]]);
	} finally {
		f.close();
	}
});

Deno.test("a new inbox starts a presence moment before its seat is adopted", () => {
	const f = fixture();
	try {
		f.projection.activity(presence(1, "bo joined", { kind: "join", name: "bo" }), true);
		f.projection.activity({
			cursor: "2",
			event: {
				at: 2,
				target: { kind: "room", id: room().id },
				notice: {
					kind: "line",
					from: ROOM_SENDER,
					text: "",
					metadata: { facts: { carries: { previews: true, typing: true } } },
				},
			},
		}, true);
		f.projection.activity(presence(3, "cy joined", { kind: "join", name: "cy" }), true);
		assertEquals(narrated(f), [["bo joined.", 1], ["cy joined.", 3]]);
	} finally {
		f.close();
	}
});

Deno.test("a late snapshot preserves the replacement inbox's presence moment", () => {
	const row = room();
	row.inbox = "old-inbox";
	row.seat = "old-seat";
	const f = fixture(row);
	try {
		f.projection.activity({
			cursor: "1",
			event: {
				at: 1,
				target: { kind: "room", id: row.id },
				notice: {
					kind: "line",
					from: ROOM_SENDER,
					text: "",
					metadata: { facts: { carries: { previews: true, typing: true } } },
				},
			},
		}, false);
		f.projection.activity(presence(2, "Ada is here", { kind: "roster", names: ["Ada"] }), false);
		f.projection.activity(presence(100, "Bo went offline", { kind: "offline", names: ["Bo"] }), false);
		row.inbox = "replacement-inbox";
		row.seat = "replacement-seat";
		f.apply();
		f.projection.activity(presence(101, "Cy went offline", { kind: "offline", names: ["Cy"] }), false);
		assertEquals(narrated(f), [["Ada is here", 2], ["Bo and Cy went offline.", 100]]);
	} finally {
		f.close();
	}
});

Deno.test("IRC presence keeps the bridge's words without bridge facts", () => {
	const f = fixture();
	try {
		f.projection.activity(presence(1, "irc/alice joined IRC", { kind: "join", name: "irc/alice" }, false), true);
		f.projection.activity(
			presence(2, "irc/alice is now irc/al", { kind: "leave", name: "irc/alice" }, false),
			true,
		);
		f.projection.activity(presence(3, "", { kind: "join", name: "irc/al" }, false), true);
		f.projection.activity({ cursor: "3" }, false);
		assertEquals(narrated(f), [["irc/alice joined IRC", 1], ["irc/alice is now irc/al", 2]]);
		const replayed = store.historyOf(f.page.projection, f.selected().key)
			.filter((item) => item.kind === "sys" && item.presence?.replayed);
		assertEquals(replayed.length, 2);
		assertEquals([...store.membersOf(f.page.projection, f.selected().key)], [["irc/al", {
			online: true,
			away: "",
		}]]);
	} finally {
		f.close();
	}
});

Deno.test("a known activity gap closes a presence moment", () => {
	const f = fixture();
	try {
		f.projection.activity(presence(1, "bo went offline", { kind: "offline", names: ["bo"] }), true);
		f.projection.activity({ cursor: "2", gap: true }, true);
		f.projection.activity(presence(3, "bo joined", { kind: "join", name: "bo" }), true);
		assertEquals(narrated(f), [["bo went offline.", 1], ["bo joined.", 3]]);
	} finally {
		f.close();
	}
});

Deno.test("a skipped source event closes open presence moments", () => {
	const f = fixture();
	try {
		f.projection.activity(presence(1, "Bo went offline", { kind: "offline", names: ["Bo"] }), false);
		f.projection.activity({ cursor: "2", unavailable: true }, false);
		f.projection.activity(presence(3, "Bo joined", { kind: "join", name: "Bo" }), false);
		assertEquals(narrated(f), [["Bo went offline.", 1], ["Bo joined.", 3]]);
	} finally {
		f.close();
	}
});

Deno.test("a gap keeps offline rows visible but only a fresh offline notice proves a return", () => {
	const f = fixture();
	try {
		const key = f.selected().key;
		f.projection.activity(presence(1, "", { kind: "offline", names: ["Bob", "Cy"] }), false);
		f.projection.activity({ cursor: "2", gap: true }, false);
		assertEquals([...store.membersOf(f.page.projection, key)].map(([name, row]) => [name, row.online]), [
			["Bob", false],
			["Cy", false],
		]);
		f.projection.activity(presence(3, "", { kind: "leave", name: "Bob" }), false);
		f.projection.activity(presence(4, "bob joined", { kind: "join", name: "bob" }), false);
		f.projection.activity(presence(5, "", { kind: "offline", names: ["Cy"] }), false);
		f.projection.activity(presence(6_000, "Cy joined", { kind: "join", name: "Cy" }), false);
		assertEquals(narrated(f), [["bob joined.", 4], ["Cy came online.", 6_000]]);
	} finally {
		f.close();
	}
});

Deno.test("a roster read while catching up is published once, as the room stands", () => {
	const f = fixture();
	try {
		const roster = () => [...store.membersOf(f.page.projection, f.selected().key)];
		f.projection.activity(presence(0, "bo joined", { kind: "join", name: "bo" }), true);
		f.projection.activity(presence(1, "cy joined", { kind: "join", name: "cy" }), true);
		f.projection.activity(presence(2, "bo left", { kind: "leave", name: "bo" }), true);
		assertEquals(roster(), [], "a room as it once stood is never drawn");
		f.projection.activity({ cursor: "2" }, false);
		assertEquals(roster(), [["cy", { online: true, away: "" }]]);
		f.projection.activity(presence(3, "bo joined", { kind: "join", name: "bo" }), false);
		assertEquals(roster().map(([name]) => name), ["cy", "bo"], "a live change is drawn as it arrives");
	} finally {
		f.close();
	}
});

Deno.test("a membership that ended while catching up publishes no roster", () => {
	const f = fixture();
	try {
		const key = f.selected().key;
		f.projection.activity(presence(0, "bo joined", { kind: "join", name: "bo" }), true);
		f.projection.activity(
			{ cursor: "1", event: { at: 1, target: { kind: "room", id: room().id }, notice: { kind: "ended" } } },
			true,
		);
		f.projection.activity({ cursor: "1" }, false);
		assertEquals([...store.membersOf(f.page.projection, key)], []);
	} finally {
		f.close();
	}
});

Deno.test("a conversation closed while catching up publishes no roster", () => {
	const f = fixture();
	try {
		const key = f.selected().key;
		f.projection.activity(presence(0, "bo joined", { kind: "join", name: "bo" }), true);
		store.forgetConv(f.page.projection, key);
		f.projection.activity({ cursor: "0" }, false);
		assertEquals(f.page.projection.get().members.has(key), false);
	} finally {
		f.close();
	}
});

Deno.test("a reopened conversation starts with no roster evidence from the retired one", () => {
	const f = fixture();
	try {
		const key = f.selected().key;
		f.projection.activity(presence(1, "", { kind: "offline", names: ["Bo", "Cy"] }), true);
		f.current.intent.conversations = [];
		f.apply();
		f.current.intent.conversations = [room()];
		f.apply();
		f.projection.activity(presence(2, "Bo joined", { kind: "join", name: "Bo" }), false);
		assertEquals(narrated(f, key), [["Bo joined.", 2]]);
		assertEquals([...store.membersOf(f.page.projection, key).keys()], ["Bo"]);
	} finally {
		f.close();
	}
});

Deno.test("someone who was typing when it happened is not typing now", () => {
	for (const conversation of [room, direct]) {
		const row = conversation();
		const f = fixture(row);
		try {
			const typing = (at: number): ActivityPage => ({
				cursor: String(at),
				event: {
					at,
					target: { kind: row.kind, id: row.id },
					notice: row.kind === "room"
						? {
							kind: "line",
							from: ROOM_SENDER,
							metadata: { presence: { kind: "typing", name: "bo", on: true } },
						}
						: { kind: "typing", on: true },
				},
			});
			const typers = () => [...f.page.projection.get().typers.get(f.selected().key) ?? []].length;
			f.projection.activity(typing(0), true);
			assertEquals(typers(), 0, row.kind);
			f.projection.activity(typing(1), false);
			assertEquals(typers(), 1, row.kind);
		} finally {
			for (const timer of f.page.typing.timers.values()) clearTimeout(timer);
			f.close();
		}
	}
});

Deno.test("a line said now ends its author's typing in a room and in a direct conversation", () => {
	for (const conversation of [room, direct]) {
		const row = conversation();
		const f = fixture(row);
		try {
			const target = { kind: row.kind, id: row.id };
			const typers = () => [...f.page.projection.get().typers.get(f.selected().key) ?? []].length;
			f.projection.activity({
				cursor: "1",
				event: {
					at: 1,
					target,
					notice: row.kind === "room"
						? {
							kind: "line",
							from: ROOM_SENDER,
							metadata: { presence: { kind: "typing", name: "bo", on: true } },
						}
						: { kind: "typing", on: true },
				},
			}, false);
			assertEquals(typers(), 1, row.kind);
			const said = { text: "hello", marker: { id: 1, change: "said" as const } };
			f.projection.activity({
				cursor: "2",
				event: {
					at: 2,
					target,
					notice: row.kind === "room" ? { kind: "line", from: "bo", ...said } : { kind: "line", ...said },
				},
			}, false);
			assertEquals([typers(), f.page.typing.timers.size], [0, 0], row.kind);
		} finally {
			for (const timer of f.page.typing.timers.values()) clearTimeout(timer);
			f.close();
		}
	}
});

Deno.test("a member who leaves or goes offline is no longer shown as typing", () => {
	for (const gone of [{ kind: "leave", name: "bo" }, { kind: "offline", names: ["bo"] }] satisfies Presence[]) {
		const f = fixture();
		try {
			const typers = () => [...f.page.projection.get().typers.get(f.selected().key) ?? []].length;
			f.projection.activity(presence(1, "", { kind: "typing", name: "bo", on: true }), false);
			assertEquals(typers(), 1, gone.kind);
			f.projection.activity(presence(2, "bo is gone", gone), false);
			assertEquals([typers(), f.page.typing.timers.size], [0, 0], gone.kind);
		} finally {
			for (const timer of f.page.typing.timers.values()) clearTimeout(timer);
			f.close();
		}
	}
});

Deno.test("a line and its presence narration carry the time the session accepted them", () => {
	const f = fixture();
	try {
		// Three changes ten seconds apart were three notices to whoever read them
		// live. Reading them back to back must not fold them into churn.
		f.projection.activity(presence(1_000, "bo joined", { kind: "join", name: "bo" }), true);
		f.projection.activity(presence(11_000, "bo went offline", { kind: "offline", names: ["bo"] }), true);
		f.projection.activity(presence(21_000, "bo joined", { kind: "join", name: "bo" }), true);
		assertEquals(narrated(f), [["bo joined.", 1_000], ["bo went offline.", 11_000], ["bo came online.", 21_000]]);
		// Changes inside one window still fold, by the same clock.
		f.projection.activity(presence(22_000, "bo went offline", { kind: "offline", names: ["bo"] }), true);
		assertEquals(narrated(f), [["bo joined.", 1_000], ["bo went offline.", 11_000], ["bo came and went.", 21_000]]);
		f.projection.activity({
			cursor: "line",
			event: {
				at: 30_000,
				target: { kind: "room", id: room().id },
				notice: { kind: "line", from: "bo", text: "back", marker: { id: 1, change: "said" } },
			},
		}, true);
		const said = store.historyOf(f.page.projection, f.selected().key).filter((item) => item.kind === "chat");
		assertEquals(said.map((item) => [item.text, item.at]), [["back", 30_000]]);
	} finally {
		f.close();
	}
});

Deno.test("presence the room states with no words is the member list's and draws no line", () => {
	const f = fixture();
	try {
		f.projection.activity(presence(1_000, "", { kind: "leave", name: "bo" }), false);
		f.projection.activity(
			presence(1_001, "", { kind: "profile", name: "cy", memberKind: "bot", about: "" }),
			false,
		);
		assertEquals(narrated(f), []);
	} finally {
		f.close();
	}
});
