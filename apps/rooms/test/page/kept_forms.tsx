// Two forms for the notices proof whose words must outlast what happens around
// them: an introduction on the reader's own card, a link on a room's card that
// asked about leaving, and an answer to an agent whose connection breaks.
import { type ComponentProps, useEffect, useState } from "react";
import { MemoryRouter } from "react-router";
import { TRANSCRIPT_KIND } from "../../lib/application_data.ts";
import type { TranscriptEntry } from "../../lib/live/transcript.ts";
import { ConvCard } from "../../web/ui/cards/ConvCard.tsx";
import { MemberCard } from "../../web/ui/cards/MemberCard.tsx";
import { CommitmentPrompt, CommitmentProvider } from "../../web/ui/commitment.tsx";
import type { DirId } from "../../web/ui/directory.ts";
import { useRoomsState } from "../../web/ui/hooks.ts";
import { Request, RequestAsker, RequestCall } from "../../web/ui/live/transcript/Request.tsx";
import { LivePlaceProvider } from "../../web/ui/live/place.ts";
import { RoomsSessionProvider } from "../../web/ui/controller/session.ts";
import { HeldView } from "../../web/ui/live/HeldView.tsx";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";
import { ManagedSessionProvider } from "../../web/ui/session/managed/context.tsx";
import { ManagedFollowing, type Wanted } from "../../web/ui/session/managed/following.ts";
import { FIRST_LINK, linkPort } from "../../web/ui/session/managed/link_port.ts";
import * as store from "../../web/ui/store.ts";
import type { PageProjection } from "../../web/ui/store/projection.ts";
import { UnsavedForms } from "../../web/ui/unsaved_forms.ts";
import { OPEN_ROOM_POLICY } from "../../lib/room/policy.ts";
import { RoomsError, SESSION_UNREACHABLE } from "../../lib/error_codes.ts";
import { fakeHandle } from "../support/managed_link.ts";
import type { RoomsManagedFollow, RoomsManagedWorkspace } from "../../../../zig-out/wasm/rooms/rooms_browser.js";

/** The reader's own card, opened from a room that carries introductions. */
export function OwnCard({ projection, directory }: { projection: PageProjection; directory: DirId }) {
	const [forms] = useState(() => new UnsavedForms());
	const about = useRoomsState((state) => state.aboutMember);
	useEffect(() => {
		const { managedAccess, members } = projection.get();
		store.patchDir(projection, directory, { nick: "ada" });
		const { key } = store.ensureRoom(projection, directory, "porch", {
			persistId: "porch",
			policy: OPEN_ROOM_POLICY,
		});
		store.setRoomMembership(projection, key, { state: "joined", seat: { key: "porch", watching: false } });
		const conv = projection.get().convs.get(key);
		if (conv?.type !== "room") throw new Error("the porch is a room");
		const carries = { ...conv.carries, profiles: true } as typeof conv.carries;
		projection.set({
			convs: new Map(projection.get().convs).set(key, { ...conv, membershipKind: "participant", carries }),
			members: new Map(members).set(key, new Map([["ada", { online: true, away: "" }]])),
			managedAccess: {
				status: "active",
				effective: { permissions: ["replaceWorkspace"] },
			} as typeof managedAccess,
			aboutMember: { conv: key, name: "ada" },
		});
		return () => projection.set({ managedAccess, aboutMember: null });
	}, []);
	/** The introduction changes from another of the reader's pages. */
	const elsewhere = () => {
		const { members } = projection.get();
		const profile = { kind: "person", about: "Written elsewhere" } as const;
		projection.set({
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
				<MemberCard about={about} canInteract onLayer={() => {}} />
			</div>
			<CommitmentPrompt />
		</CommitmentProvider>
	);
}

/** A room's card, opened by the mark in the title that asks about leaving. */
export function LeaveCard({ projection, directory }: { projection: PageProjection; directory: DirId }) {
	const [forms] = useState(() => new UnsavedForms());
	const [session] = useState(() =>
		fakeHandle<ManagedRoomsSession>({ permits: () => true, current: null, subscribe: () => () => {} })
	);
	const state = useRoomsState((held) => held);
	const conv = store.activeConv(projection);
	useEffect(() => {
		const { activeKey } = projection.get();
		const { key } = store.ensureRoom(projection, directory, "attic", {
			persistId: "attic",
			policy: OPEN_ROOM_POLICY,
		});
		store.setRoomMembership(projection, key, { state: "joined", seat: { key: "attic", watching: false } });
		projection.set({ activeKey: key });
		store.showAboutConv(projection, "about", true);
		return () => {
			store.closeAboutConv(projection);
			projection.set({ activeKey });
		};
	}, []);
	return (
		<MemoryRouter>
			<ManagedSessionProvider value={session}>
				<CommitmentProvider unsavedForms={forms}>
					<ConvCard
						canInteract
						conv={state.aboutConv && conv?.type === "room" ? conv : null}
						archiveShares={[]}
						initialPane={state.aboutConvPane}
						request={state.aboutConvRequest}
						administeredBridge={null}
						dir={state.dirs.get(directory) ?? null}
						homeDirectory={null}
						mark={undefined}
						standing=""
						follows="you"
						online
						open={state.aboutConv}
						askingLeave={state.aboutConvLeave}
						onLayer={() => {}}
					/>
				</CommitmentProvider>
			</ManagedSessionProvider>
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
	const following = new ManagedFollowing(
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
	const [session] = useState(() => fakeHandle<ManagedRoomsSession>({ following: turns.following }));
	useEffect(() => nested ? turns.following.want(asked) : undefined, []);
	return (
		<ManagedSessionProvider value={session}>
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
		</ManagedSessionProvider>
	);
}

/** A question answered by a line in its thread, from a room whose seat can go. */
export function AskedInThread({ projection, directory, ask }: {
	projection: PageProjection;
	directory: DirId;
	ask: () => Promise<void>;
}) {
	const [session] = useState(() =>
		fakeHandle<ComponentProps<typeof RoomsSessionProvider>["value"]>({ act: () => ask() })
	);
	const [seated, setSeated] = useState(true);
	const [ended, setEnded] = useState<"answered" | "closed" | null>(null);
	const [key] = useState(() =>
		store.ensureRoom(projection, directory, "workshop", { persistId: "workshop", policy: OPEN_ROOM_POLICY }).key
	);
	useEffect(() => {
		const { managedAccess } = projection.get();
		projection.set({
			managedAccess: {
				status: "active",
				effective: { permissions: ["interactWorkspace"] },
			} as typeof managedAccess,
		});
		return () => projection.set({ managedAccess });
	}, []);
	useEffect(() => {
		store.setRoomMembership(
			projection,
			key,
			seated
				? { state: "joined", seat: { key: "workshop", watching: false } }
				: { state: "unavailable", issue: "" },
		);
		const conv = projection.get().convs.get(key);
		if (conv?.type !== "room") throw new Error("the workshop is a room");
		projection.set({ convs: new Map(projection.get().convs).set(key, { ...conv, membershipKind: "participant" }) });
	}, [seated]);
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
		<RoomsSessionProvider value={session}>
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
		</RoomsSessionProvider>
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
