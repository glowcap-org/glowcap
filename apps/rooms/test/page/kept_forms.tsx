// Two forms for the notices proof whose words must outlast what happens around
// them: an introduction on the reader's own card, and an answer to an agent
// whose connection breaks.
import { useEffect, useState } from "react";
import type { TranscriptEntry } from "../../lib/live/transcript.ts";
import { MemberCard } from "../../web/ui/cards/MemberCard.tsx";
import { CommitmentPrompt, CommitmentProvider } from "../../web/ui/commitment.tsx";
import type { DirId } from "../../web/ui/directory.ts";
import { useRoomsState } from "../../web/ui/hooks.ts";
import { Request, RequestCall } from "../../web/ui/live/transcript/Request.tsx";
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
