// Two forms for the notices proof whose words must outlast what happens around
// them: an introduction on the reader's own card, and an answer to an agent
// whose connection breaks.
import { useEffect, useState } from "react";
import { TRANSCRIPT_KIND } from "../../lib/application_data.ts";
import type { TranscriptEntry } from "../../lib/live/transcript.ts";
import { MemberCard } from "../../web/ui/cards/MemberCard.tsx";
import { CommitmentPrompt, CommitmentProvider } from "../../web/ui/commitment.tsx";
import type { DirId } from "../../web/ui/directory.ts";
import { useRoomsState } from "../../web/ui/hooks.ts";
import { Request, RequestCall } from "../../web/ui/live/transcript/Request.tsx";
import { LiveOpened } from "../../web/ui/live/LiveOpened.tsx";
import { ManagedSessionProvider } from "../../web/ui/session/managed/context.tsx";
import type { Followed } from "../../web/ui/session/managed/following.ts";
import * as store from "../../web/ui/store.ts";
import type { PageProjection } from "../../web/ui/store/projection.ts";
import { UnsavedForms } from "../../web/ui/unsaved_forms.ts";
import { OPEN_ROOM_POLICY } from "../../lib/room/policy.ts";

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
		store.setRoomMembership(projection, key, "joined", "", "porch");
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
	return (
		<CommitmentProvider unsavedForms={forms}>
			<div id="ownCard">
				<MemberCard about={about} canInteract onLayer={() => {}} />
			</div>
			<CommitmentPrompt />
		</CommitmentProvider>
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
const turn: Followed = {
	phase: "following",
	calls: true,
	copy: {
		revision: "1",
		state: JSON.stringify({
			head: { title: "Set up the server", producer: "bot", progress: "waiting", stop: null, within: null },
			entries: [asking],
			gone: 0,
			next: 2,
		}),
	},
};
const following = {
	read: () => turn,
	want: () => () => {},
	subscribe: () => () => {},
	call: () => Promise.resolve(""),
	retry() {},
};
const asked = { kind: TRANSCRIPT_KIND, link: "turn", depth: "whole", under: [] } as const;

/** An agent's turn in its own view, which waits for an answer in writing. */
export function OpenedTurn() {
	const [forms] = useState(() => new UnsavedForms());
	const [open, setOpen] = useState(true);
	const session = { following } as unknown as Parameters<typeof ManagedSessionProvider>[0]["value"];
	return (
		<ManagedSessionProvider value={session}>
			<CommitmentProvider unsavedForms={forms}>
				<LiveOpened word={TRANSCRIPT_KIND} whole={asked} open={open} onClose={() => setOpen(false)} />
				<CommitmentPrompt />
			</CommitmentProvider>
		</ManagedSessionProvider>
	);
}

/** An agent's question the reader answers in writing. */
export function AskedInWriting({ at, sent }: { at: "reached" | "cut off" | "settled"; sent: string[] }) {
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
		return Promise.resolve("");
	};
	return (
		<div id="question">
			<RequestCall.Provider value={at === "reached" ? call : null}>
				<Request request={request} entry={entry} />
			</RequestCall.Provider>
		</div>
	);
}
