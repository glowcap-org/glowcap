// The page a thread's tests draw on: a room and a direct conversation, the
// history a thread holds, and the session's view of it, drawn the way the page
// draws it with no live session.
/// <reference lib="dom" />
import "../support/match_media.ts";
import { createElement as h, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { THREAD_KIND } from "../../lib/application_data.ts";
import { THREAD_OPEN_WATCHES } from "../../lib/live/thread_sample.ts";
import { actBody, type LineAct, type LinePlace } from "../../lib/room/thread_line.ts";
import type { RoomsBrowserController } from "../../web/ui/controller/browser.ts";
import { RoomsBrowserProvider } from "../../web/ui/controller/browser.ts";
import { type RoomsSessionController, RoomsSessionProvider } from "../../web/ui/controller/session.ts";
import type { Conv, DmConv, Item, RoomConv } from "../../web/ui/rooms/conversation.ts";
import { ensureRoom } from "../../web/ui/store/convs.ts";
import { RoomsProjectionProvider } from "../../web/ui/hooks.ts";
import { WritingProvider } from "../../web/ui/panes/writing.tsx";
import { ModalProvider } from "../../web/ui/behavior/modal.ts";
import { Log } from "../../web/ui/panes/Log.tsx";
import { Composer } from "../../web/ui/panes/Composer.tsx";
import { ManagedSessionProvider } from "../../web/ui/session/managed/context.tsx";
import { frameOf } from "../../web/ui/live/frame.ts";
import type { LiveCall, LiveKind } from "../../web/ui/live/kind.ts";
import { openedKind } from "../../web/ui/live/opened_kinds.ts";
import { type LivePlace, LivePlaceProvider } from "../../web/ui/live/place.ts";
import { following, wholeSample as fixtureSample, withHead } from "../../web/ui/live/sample.ts";
import { type ConversationColumn, ConversationColumnContext } from "../../web/ui/panes/conversation_column.ts";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";
import { openDir, patchDir } from "../../web/ui/store/dirs.ts";
import { PageProjection } from "../../web/ui/store/projection.ts";
import { fakeHandle } from "../support/managed_link.ts";
import { registrationId } from "../support/registration.ts";
import { dirId } from "../../web/ui/rooms/directory.ts";
import { initializeApplication } from "../support/application.ts";

await initializeApplication();
export const PUBLIC = "public-turn-link";
const ANN = "a".repeat(32);
export const wholeSample = withHead(fixtureSample, { room_askers: [ANN] });
const home = dirId("127.0.0.1:1");
export const room = ((): RoomConv => {
	const projection = new PageProjection();
	try {
		return {
			...ensureRoom(projection, home, "general", { persistId: "general" }),
			membership: { state: "joined" },
			membershipKind: "participant",
		};
	} finally {
		projection.dispose();
	}
})();
export const direct: DmConv = {
	type: "dm",
	id: "builder",
	persistId: "dm-builder",
	key: "dm:builder",
	dir: home,
	peerRegistrationId: registrationId(7),
	line: { state: "live" },
};
/** The word the sample thread names. */
export const WORD = "0123456789abcdef0123456789abcdef";
const inThread: LinePlace = { kind: "in", word: WORD };

/** The managed viewer a composer reads its draft's standing from: it holds
 * no failure. */
const viewer = fakeHandle<ManagedRoomsSession>({
	subscribe: () => () => {},
	drafts: fakeHandle<ManagedRoomsSession["drafts"]>({ failure: () => undefined }),
	following: fakeHandle<ManagedRoomsSession["following"]>({
		want: () => () => {},
		subscribe: () => () => {},
		// The turn names the sample thread, and the thread names its word.
		read: (wanted) =>
			wanted.under.length === 0
				? following(withHead(wholeSample, { within: { kind: THREAD_KIND, reference: 1 } }))
				: { phase: "following", copy: { revision: "1", state: THREAD_OPEN_WATCHES }, calls: false },
	}),
});

/** A line `from` said, as the reader `reader` holds it. */
export function line(
	id: number,
	from: string,
	text: string,
	more: Partial<Extract<Item, { kind: "chat" }>> = {},
): Item {
	return { kind: "chat", id, from, text, mine: from === "ann", at: id, lineId: id, ...more };
}

export const act = (verb: LineAct["verb"], body: string): LineAct => ({ on: PUBLIC, verb, body: actBody(body) });

// ann and bo asked the sample's first turn in the main stream (lines 41 and
// 42), builder answered on line 43 and opened its thread there, and the
// thread holds what was said and done in it since.
export const HISTORY: readonly Item[] = [
	line(41, "ann", "look at the build"),
	line(42, "bo", "and the tests"),
	line(43, "builder", "On it", { place: { kind: "opens", word: WORD } }),
	line(44, "cy", "lunch, anyone?"),
	line(45, "bo", "try the other branch", { place: inThread }),
	line(46, "ann", "and keep it short", { place: inThread }),
	line(47, "ann", "", { place: inThread, act: act("stop", "") }),
	line(48, "bo", "", { place: inThread, act: act("set", '{"id":"model","value":"sonnet"}') }),
	line(49, "ann", "", { place: inThread, act: act("answer", '{"entry":8,"answer":{"choice":0,"text":""}}') }),
];

export const column: ConversationColumn = {
	publications: null,
	publishSessions: () => {},
	Log,
	Composer,
};

export function kindOf(word: string): LiveKind {
	const kind = openedKind(word);
	if (kind == null) throw new Error(`the ${word} kind is registered`);
	return kind;
}
export const settles: LiveCall = () => Promise.resolve("");

/** `node` drawn on a page whose conversation holds `history`, at `place`,
 * with `session` posting what the page posts and `prepare` setting the rest. */
export function onPage(
	node: ReactNode,
	place: LivePlace | null,
	history: readonly Item[] = HISTORY,
	session: Partial<RoomsSessionController> = {},
	canPost = true,
	prepare: (projection: PageProjection) => void = () => {},
): string {
	const projection = new PageProjection();
	openDir(projection, home, "127.0.0.1:1");
	patchDir(projection, home, { nick: "ann", session: "connected" });
	projection.set({
		convs: new Map<string, Conv>([[room.key, room], [direct.key, direct]]),
		histories: new Map([[place?.conv ?? room.key, history]]),
		managedAccess: {
			status: "active",
			effective: { permissions: canPost ? ["observeWorkspace", "interactWorkspace"] : ["observeWorkspace"] },
		},
	});
	prepare(projection);
	projection.api.getInitialState = projection.api.getState;
	try {
		return renderToStaticMarkup(
			h(
				RoomsProjectionProvider,
				{ value: projection },
				h(
					RoomsBrowserProvider,
					{ value: fakeHandle<RoomsBrowserController>({}) },
					h(
						RoomsSessionProvider,
						{ value: fakeHandle<RoomsSessionController>(session) },
						h(
							ConversationColumnContext.Provider,
							{ value: column },
							h(
								ManagedSessionProvider,
								{ value: viewer },
								h(
									ModalProvider,
									null,
									h(
										LivePlaceProvider,
										{ value: place },
										h(WritingProvider, {
											conv: projection.get().convs.get(place?.conv ?? room.key) ?? null,
										}, node),
									),
								),
							),
						),
					),
				),
			),
		);
	} finally {
		projection.dispose();
	}
}

export const at = (reader: string): LivePlace => ({
	poster: "builder",
	room: "#general",
	reader,
	seatAuthor: reader.toLowerCase() === "ann" ? ANN : "b".repeat(32),
	conv: room.key,
	line: PUBLIC,
});

/** The session's view of the conversation, read by `reader`. */
export function threadLines(reader = "ann", history: readonly Item[] = HISTORY): string {
	const frame = frameOf(
		kindOf(THREAD_KIND),
		{ phase: "following", copy: { revision: "1", state: THREAD_OPEN_WATCHES }, calls: false },
		settles,
	);
	if (frame.form !== "reading") throw new Error("the thread reads");
	return onPage(frame.reading.opened.body, at(reader), history);
}
