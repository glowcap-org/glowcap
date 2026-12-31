// Two forms for the notices proof whose words must outlast what happens around
// them: an introduction on the reader's own card, a link on a room's card that
// asked about leaving, and an answer to an agent whose connection breaks.
import type { DirId } from "../../web/ui/rust/directory_id.ts";
import { type ComponentProps, useEffect, useState } from "react";
import { MemoryRouter } from "react-router";
import { TRANSCRIPT_KIND } from "../../lib/generated/application_data.ts";
import type { TranscriptEntry } from "../../lib/live/transcript.ts";
import { ConvCard } from "../../web/ui/cards/ConvCard.tsx";
import { MemberCard } from "../../web/ui/cards/MemberCard.tsx";
import { CommitmentPrompt, CommitmentProvider } from "../../web/ui/behavior/commitment.tsx";
import { Request, RequestAsker, RequestCall } from "../../web/ui/live/transcript/Request.tsx";
import { LivePlaceProvider } from "../../web/ui/live/place.ts";
import { SessionActsProvider } from "../../web/ui/session/acts.ts";
import { HeldView } from "../../web/ui/live/HeldView.tsx";
import type { RoomsSession } from "../../web/ui/session/session.ts";
import { SessionProvider } from "../../web/ui/session/context.tsx";
import { SessionFollowing, type Wanted } from "../../web/ui/session/following.ts";
import { FIRST_LINK, linkPort } from "../../web/ui/session/link/link_port.ts";
import * as state from "../../web/ui/state/all.ts";
import type { RoomConv } from "../../web/ui/state/chat/conversation.ts";
import type { RoomsStore } from "../../web/ui/state/store.ts";
import { UnsavedForms } from "../../web/ui/state/view/unsaved_forms.ts";
import { OPEN_ROOM_POLICY } from "../../lib/room/policy.ts";
import { RoomsError, SESSION_UNREACHABLE } from "../../lib/error_codes.ts";
import { fakeHandle } from "../support/attached_link.ts";
import type { RoomsManagedFollow, RoomsManagedWorkspace } from "../../../../zig-out/wasm/rooms/rooms_browser.js";

/** The reader's own card, opened from a room that carries introductions. */
export function OwnCard({ store, directory }: { store: RoomsStore; directory: DirId }) {
	const [forms] = useState(() => new UnsavedForms());
	useEffect(() => {
		const { access, members } = store.get();
		state.patchDir(store, directory, { nick: "ada" });
		const { key } = state.ensureRoom(store, directory, "porch", {
			persistId: "porch",
			policy: OPEN_ROOM_POLICY,
		});
		state.setRoomMembership(store, key, { state: "joined", seat: { key: "porch", watching: false } });
		const conv = store.get().convs.get(key);
		if (conv?.type !== "room") throw new Error("the porch is a room");
		const carries = { ...conv.carries, profiles: true } as typeof conv.carries;
		store.set({
			convs: new Map(store.get().convs).set(key, { ...conv, membershipKind: "participant", carries }),
			members: new Map(members).set(key, new Map([["ada", { online: true, away: "" }]])),
			access: {
				status: "active",
				effective: { permissions: ["interactWorkspace", "replaceWorkspace"] },
			} as typeof access,
		});
		state.openLayer(store, { kind: "member", about: { conv: key, name: "ada" } });
		return () => {
			state.closeLayer(store, "member");
			store.set({ access });
		};
	}, [store, directory]);
	/** The introduction changes from another of the reader's pages. */
	const elsewhere = () => {
		const { members } = store.get();
		const profile = { kind: "person", about: "Written elsewhere" } as const;
		store.set({
			members: new Map([...members].map(([key, held]) => [
				key,
				new Map([...held].map(([name, member]) => [name, { ...member, profile }])),
			])),
		});
	};
	return (
		<CommitmentProvider unsavedForms={forms}>
			<button type="button" id="introducedElsewhere" onClick={elsewhere}>Elsewhere</button>
			<div id="ownCard">
				<MemberCard />
			</div>
			<CommitmentPrompt />
		</CommitmentProvider>
	);
}

/** A room's card, opened by the mark in the title that asks about leaving. */
export function LeaveCard({ store, directory }: { store: RoomsStore; directory: DirId }) {
	const [forms] = useState(() => new UnsavedForms());
	const [session] = useState(() =>
		fakeHandle<RoomsSession>({ permits: () => true, current: null, subscribe: () => () => {} })
	);
	useEffect(() => {
		const { activeKey } = store.get();
		const { key } = state.ensureRoom(store, directory, "attic", {
			persistId: "attic",
			policy: OPEN_ROOM_POLICY,
		});
		state.setRoomMembership(store, key, { state: "joined", seat: { key: "attic", watching: false } });
		store.set({ activeKey: key });
		state.openConversationCard(store, "about", true);
		return () => {
			state.closeLayer(store, "conversation");
			store.set({ activeKey });
		};
	}, [store, directory]);
	const membership = (state: RoomConv["membership"]) => {
		const [key, conv] = [...store.get().convs].find(([, conv]) =>
			conv.type === "room" && conv.persistId === "attic"
		)!;
		if (conv.type !== "room") throw new Error("the attic is a room");
		store.set({ convs: new Map(store.get().convs).set(key, { ...conv, held: true, membership: state }) });
	};
	return (
		<MemoryRouter>
			<button type="button" id="roomLost" onClick={() => membership({ state: "unavailable", issue: "" })}>
				Lost
			</button>
			<button type="button" id="roomReturning" onClick={() => membership({ state: "joining" })}>Returning</button>
			<SessionProvider value={session}>
				<CommitmentProvider unsavedForms={forms}>
					<ConvCard />
				</CommitmentProvider>
			</SessionProvider>
		</MemoryRouter>
	);
}

const asking = {
	id: 1,
	label: "question",
	voice: "producer",
	title: "Question",
	status: "active",
	outlined: false,
	began: 1,
	ended: null,
	content: {
		body: {
			request: {
				prompt: "Which port?",
				choices: [],
				free_text: true,
				answer: null,
				control: { word: "answer", reference: 1 },
			},
		},
	},
};
const turn = JSON.stringify({
	head: { title: "Set up the server", producer: "bot", progress: "waiting", stop: null, within: null },
	entries: [asking],
	gone: 0,
	next: 2,
});
const asked: Wanted = { kind: TRANSCRIPT_KIND, link: "turn", depth: "whole", under: [] };
const FIRST_COPY = "0:0:0";
const within: Wanted = {
	...asked,
	under: [{ number: 1, kind: TRANSCRIPT_KIND, selected: { generation: FIRST_LINK, token: FIRST_COPY } }],
};

/** The session's own following of the turn, over a connection that breaks and
 * comes back. Its first read answers, and the next waits. */
function followedTurn(ask: () => Promise<void>) {
	let waiting: PromiseWithResolvers<never>[] = [];
	const workspace = fakeHandle<RoomsManagedWorkspace>({
		liveFollowing: () => {
			let read = false;
			return Promise.resolve(fakeHandle<RoomsManagedFollow>({
				read: () => {
					if (read) {
						const next = Promise.withResolvers<never>();
						waiting.push(next);
						return next.promise;
					}
					read = true;
					return Promise.resolve({
						stopped: null,
						current: FIRST_COPY,
						children: FIRST_COPY,
						copy: { revision: "1", state: turn },
					});
				},
				call: () => ask().then(() => ""),
				release: () => Promise.resolve(),
				free() {},
			}));
		},
	});
	let link = { generation: FIRST_LINK, workspace };
	const following = new SessionFollowing(
		linkPort({
			current: () => link,
			lost() {},
			available: () => Promise.resolve(false),
			ready: () => Promise.resolve(),
		}),
		() => true,
	);
	return {
		following,
		lose() {
			for (const read of waiting) read.reject(new RoomsError(SESSION_UNREACHABLE, "the connection broke"));
			waiting = [];
		},
		relink() {
			link = { generation: link.generation + 1, workspace };
			following.relink();
		},
	};
}

/** An agent's turn in its own view, which waits for an answer in writing. A
 * turn `nested` in another is read through the copy of that one. */
export function OpenedTurn({ ask, nested }: { ask: () => Promise<void>; nested: boolean }) {
	const [forms] = useState(() => new UnsavedForms());
	const [open, setOpen] = useState(true);
	const [turns] = useState(() => followedTurn(ask));
	const [session] = useState(() => fakeHandle<RoomsSession>({ following: turns.following }));
	useEffect(() => nested ? turns.following.want(asked) : undefined, [turns, nested]);
	return (
		<SessionProvider value={session}>
			<CommitmentProvider unsavedForms={forms}>
				<HeldView
					word={TRANSCRIPT_KIND}
					whole={nested ? within : asked}
					open={open}
					onClose={() => setOpen(false)}
				/>
				<CommitmentPrompt />
				<button type="button" id="turnOpen" onClick={() => setOpen(true)}>Open</button>
				<button type="button" id="turnLose" onClick={turns.lose}>Lose</button>
				<button type="button" id="turnRelink" onClick={turns.relink}>Relink</button>
			</CommitmentProvider>
		</SessionProvider>
	);
}

/** A question answered by a line in its thread, from a room whose seat can go. */
export function AskedInThread({ store, directory, ask }: {
	store: RoomsStore;
	directory: DirId;
	ask: () => Promise<void>;
}) {
	const [acts] = useState(() =>
		fakeHandle<ComponentProps<typeof SessionActsProvider>["value"]>({ act: () => ask() })
	);
	const [seated, setSeated] = useState(true);
	const [ended, setEnded] = useState<"answered" | "closed" | null>(null);
	const [key] = useState(() =>
		state.ensureRoom(store, directory, "workshop", { persistId: "workshop", policy: OPEN_ROOM_POLICY }).key
	);
	useEffect(() => {
		const { access } = store.get();
		store.set({
			access: {
				status: "active",
				effective: { permissions: ["interactWorkspace"] },
			} as typeof access,
		});
		return () => store.set({ access });
	}, [store]);
	useEffect(() => {
		state.setRoomMembership(
			store,
			key,
			seated
				? { state: "joined", seat: { key: "workshop", watching: false } }
				: { state: "unavailable", issue: "" },
		);
		const conv = store.get().convs.get(key);
		if (conv?.type !== "room") throw new Error("the workshop is a room");
		store.set({ convs: new Map(store.get().convs).set(key, { ...conv, membershipKind: "participant" }) });
	}, [store, key, seated]);
	const place = {
		poster: "builder",
		room: "workshop",
		reader: "ada",
		seatAuthor: seated ? "ada" : undefined,
		conv: key,
		line: "turn",
		lineThread: "thread",
	};
	const request = {
		prompt: "Which port?",
		choices: [],
		free_text: true,
		answer: ended === "answered" ? { choice: null, text: "the usual" } : null,
		control: null,
	};
	const entry = fakeHandle<TranscriptEntry>({
		id: 1,
		title: "Question",
		label: "question",
		status: ended === null ? "pending" : ended === "answered" ? "completed" : "declined",
		ended: ended === null ? null : 1,
		content: { body: { request } },
	} as unknown as Partial<TranscriptEntry>);
	return (
		<SessionActsProvider value={acts}>
			<LivePlaceProvider value={place}>
				<button type="button" id="seat" onClick={() => setSeated((held) => !held)}>Seat</button>
				<button type="button" id="threadAnswered" onClick={() => setEnded("answered")}>Answered</button>
				<button type="button" id="threadClosed" onClick={() => setEnded("closed")}>Closed</button>
				<div id="question">
					<RequestAsker.Provider value={seated}>
						<Request request={request} entry={entry} />
					</RequestAsker.Provider>
				</div>
			</LivePlaceProvider>
		</SessionActsProvider>
	);
}

/** An agent's question the reader answers in writing. */
export function AskedInWriting({ at, sent, ask }: {
	at: "reached" | "cut off" | "settled";
	sent: string[];
	ask: () => Promise<void>;
}) {
	const request = {
		prompt: "Which port?",
		choices: ["8080"],
		free_text: true,
		answer: null,
		control: { word: "answer", reference: 1 },
	};
	const entry = {
		id: 1,
		title: "Question",
		label: "question",
		status: at === "settled" ? "declined" : "pending",
		ended: at === "settled" ? 1 : null,
		content: { body: { request } },
	} as unknown as TranscriptEntry;
	const call = (_control: number, _verb: string, body: string) => {
		sent.push(body);
		return ask().then(() => "");
	};
	return (
		<div id="question">
			<RequestCall.Provider value={at === "reached" ? call : null}>
				<Request request={request} entry={entry} />
			</RequestCall.Provider>
		</div>
	);
}
