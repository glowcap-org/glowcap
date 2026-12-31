// Match activity/projection.rs and the browser reader's merged history field.
import { assert, assertEquals } from "../../assert.ts";
import { activityNotice } from "../../../web/ui/session/managed/model.ts";
import { ActivityDelivery } from "../../../web/ui/session/managed/activity.ts";
import * as store from "../../../web/ui/store.ts";
import { dirId } from "../../../web/ui/rooms/directory.ts";
import { direct, fixture, room } from "./fixture.ts";
import { FIRST_LINK } from "../../../web/ui/session/managed/link/link_port.ts";

const FIRST = { generation: FIRST_LINK };

for (const conversation of [room, direct]) {
	for (const history of [null, { source: "recorder", generation: "membership", id: "1" }]) {
		Deno.test(`managed ${conversation().kind} renders live messages with ${history == null ? "no" : "recorded"} history`, () => {
			const row = conversation();
			const f = fixture(row);
			try {
				f.current.intent.keepHistory = history != null;
				f.projection.activity(
					new ActivityDelivery(
						{
							cursor: "1",
							event: {
								at: 0,
								target: { kind: row.kind, id: row.id },
								notice: {
									kind: "line",
									from: "bo",
									text: "live message",
									marker: { id: 1, change: "said" },
									metadata: null,
									previewUrls: [],
									history,
								},
							},
						},
						false,
						FIRST,
					).take(),
					false,
				);
				const lines = store.historyOf(f.page.projection, f.selected().key).filter((item) =>
					item.kind === "chat"
				);
				assertEquals(lines.map((item) => item.text), ["live message"]);
				assertEquals(lines[0].history ?? null, history);
			} finally {
				f.close();
			}
		});
	}
}

for (const change of ["edited", "refiled", "withdrawn"] as const) {
	Deno.test(`managed sender ${change} accepts Rust's absent operation correlation`, () => {
		const row = direct();
		const f = fixture(row);
		const history = { source: "recorder", generation: "sender", id: "1" };
		const notice = {
			kind: "line",
			from: "ada",
			text: "original",
			marker: { id: 1, change: "said" },
			metadata: { operation: "post" },
			previewUrls: [],
			history,
		};
		const apply = (notice: unknown) =>
			f.projection.activity(
				new ActivityDelivery(
					{
						cursor: "1",
						event: { at: 0, target: { kind: "direct", id: row.id }, notice },
					},
					false,
					FIRST,
				).take(),
				false,
			);
		try {
			apply(notice);
			const update = {
				...notice,
				text: change === "withdrawn" ? "" : "changed",
				marker: { id: 1, change },
				metadata: { operation: null },
			};
			assertEquals(activityNotice(update), update);
			apply(update);
			const lines = store.historyOf(f.page.projection, f.selected().key).filter((item) => item.kind === "chat");
			assertEquals(lines.length, 1);
			// Withdrawal hides the content while retaining the local history item.
			assertEquals(lines[0].text, change === "withdrawn" ? notice.text : update.text);
			assertEquals(lines[0].withdrawn === true, change === "withdrawn");
		} finally {
			f.close();
		}
	});
}

Deno.test("managed discovery applies the Rust snapshot's omitted count", () => {
	const f = fixture();
	const entry = {
		id: "publication",
		name: "garden",
		kind: "local",
		count: 1,
		origin: "",
		proof: "local",
		offers: "participant",
	};
	const peer = { name: "bo", registrationId: "00000000-0000-4000-8000-000000000001" };
	try {
		const notice = {
			kind: "discoverySnapshot",
			snapshot: { rooms: [entry], peers: [peer], omitted: 2 },
			history: null,
		};
		const parsed = activityNotice(notice);
		assert(parsed?.kind === "discoverySnapshot", "a Rust discovery snapshot must be admitted");
		assertEquals(parsed.snapshot, notice.snapshot);
		f.projection.activity(
			new ActivityDelivery(
				{
					cursor: "1",
					event: { at: 0, target: { kind: "discovery", id: "directory" }, notice },
				},
				false,
				FIRST,
			).take(),
			false,
		);
		const directory = f.page.projection.get().dirs.get(dirId("directory"))!;
		assertEquals([...directory.liveRooms.values()], [entry]);
		assertEquals([...directory.dmablePeers.values()], [peer]);
		assertEquals(directory.session, "connected");
	} finally {
		f.close();
	}
});

for (
	const notice of [
		{ kind: "occupancy", listed: true, claimable: null },
		{ kind: "mintInboxFor", peer: "bo", registration: "registration", opening: null },
		{ kind: "directRequested", peer: "bo", registration: "registration", opening: null },
	]
) {
	Deno.test(`managed ${notice.kind} accepts Rust's absent optional value`, () => {
		assertEquals(activityNotice(notice), notice);
	});
}

for (
	const notice of [
		{ kind: "line", history: { source: "recorder", generation: "membership", id: 1 } },
		{ kind: "line", metadata: { operation: 1 } },
		{ kind: "occupancy", listed: true, claimable: "yes" },
		{ kind: "mintInboxFor", opening: 1 },
		{ kind: "handArchive", directory: "example", scope: "everything", conversation: null },
		{ kind: "offerArchive", directory: "example", conversation: null },
		{ kind: "discoverySnapshot", snapshot: { rooms: [], peers: [], omitted: "2" } },
	]
) {
	Deno.test(`managed ${notice.kind} rejects a malformed projection field`, () => {
		assertEquals(activityNotice(notice), null);
	});
}

Deno.test("a restored room has not heard its policy until its directory answers", () => {
	const row = room();
	assert(row.kind === "room", "room fixture");
	const f = fixture(row);
	try {
		const restored = f.selected();
		assert(restored.type === "room", "room projection");
		// The private-room address waits on this rather than reading the open
		// default as the room's word.
		assertEquals(restored.policyHeard, false);
		assertEquals(restored.held, false);
		f.projection.activity({
			cursor: "1",
			gap: false,
			event: {
				at: 0,
				target: { kind: "room", id: row.id },
				notice: { kind: "occupancy", listed: false, claimable: true },
			},
		}, false);
		const answered = f.selected();
		assert(answered.type === "room", "room projection");
		assertEquals(answered.policyHeard, true);
		assertEquals(answered.held, true);
	} finally {
		f.close();
	}
});

Deno.test("managed line notices store the links each event says", () => {
	const row = direct();
	const f = fixture(row);
	const transcript = "ocapn://abc.tcp-testing-only/s/one";
	const other = "ocapn://abc.tcp-testing-only/s/two";
	const history = { source: "recorder", generation: "sender", id: "1" };
	const send = (change: "said" | "edited" | "refiled" | "withdrawn", links: unknown) => {
		const notice = {
			kind: "line",
			from: "ada",
			text: change === "withdrawn" ? "" : change,
			marker: { id: 1, change },
			metadata: null,
			previewUrls: [],
			links,
			history,
		};
		assertEquals(activityNotice(notice), notice);
		f.projection.activity(
			new ActivityDelivery(
				{ cursor: "1", event: { at: 0, target: { kind: "direct", id: row.id }, notice } },
				false,
				FIRST,
			).take(),
			false,
		);
		const lines = store.historyOf(f.page.projection, f.selected().key).filter((item) => item.kind === "chat");
		assertEquals(lines.length, 1);
		return lines[0].links;
	};
	try {
		assertEquals(send("said", [["transcript", transcript]]), [["transcript", transcript]]);
		assertEquals(send("edited", [["transcript", transcript]]), [["transcript", transcript]]);
		assertEquals(send("refiled", [["transcript", transcript], ["transcript", other]]), [
			["transcript", transcript],
			["transcript", other],
		]);
		assertEquals(send("withdrawn", []), undefined);
		for (
			const refused of [
				[["transcript"]],
				[["a".repeat(17), transcript]],
				Array(5).fill(["transcript", transcript]),
			]
		) {
			assertEquals(activityNotice({ kind: "line", text: "x", links: refused }), null);
		}
	} finally {
		f.close();
	}
});
