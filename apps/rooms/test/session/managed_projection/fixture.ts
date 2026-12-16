// Presentation fixtures exercise managed intent and activity without a Host.
import type {
	ConversationIntent,
	DirectIntent,
	RoomIntent,
	WorkspaceSnapshot,
} from "../../../web/ui/session/managed/model.ts";
import type { ManagedRoomsSession } from "../../../web/ui/session/managed/session.ts";
import type { ManagedOperation } from "../../../web/ui/session/managed/operation.ts";
import type { ManagedNavigation } from "../../../web/ui/session/managed/navigation.ts";
import { ManagedProjection } from "../../../web/ui/session/managed/projection.ts";
import { ChangeEndings, type ReceiptVerdict } from "../../../web/ui/session/managed/effects_link.ts";
import type { SentWords } from "../../../web/ui/store/ended_changes.ts";
import { presentationFiles } from "../../../web/ui/session/managed/files.ts";
import { RoomsPage } from "../../../web/ui/page.ts";
import { given, memoryMarks } from "../../support/restore_marks.ts";
import { readReturned } from "../../../web/ui/composer/ReturnedNotice.tsx";
import type { Given } from "../../../web/ui/session/managed/restore_marks.ts";
import * as store from "../../../web/ui/store.ts";

export function room(): RoomIntent {
	return {
		kind: "room",
		id: "conversation",
		directory: "directory",
		name: "garden",
		access: null,
		control: null,
		reconnect: "manual",
		standing: null,
		draft: "unfinished",
	};
}
export function direct(): DirectIntent {
	return {
		kind: "direct",
		id: "conversation",
		directory: "directory",
		peer: "bo",
		access: "route-one",
		closed: false,
		draft: "",
	};
}

export function fixture(conversation: ConversationIntent = room(), addresses: (string | null)[] = []) {
	const page = new RoomsPage();
	const current: WorkspaceSnapshot = {
		revision: "1",
		intent: {
			version: 1,
			directories: [{
				id: "directory",
				access: "directory-access",
				home: true,
				nick: "ada",
				nickAllocation: "exact",
				standing: null,
			}],
			conversations: [conversation],
			invitations: [],
			active: conversation.id,
			standing: "",
			ignored: [],
			keepHistory: true,
			connection: "relay",
			archive: null,
			archiveControl: null,
			operators: [],
			peering: [],
		},
		addresses,
	};
	// The words given back into each draft, as the session's drafts mark them,
	// and what the session holds of each draft a test gave words back into.
	const marks = memoryMarks();
	const held = new Map<string, string>();
	let staged: string | undefined;
	const pending: string[] = [];
	const operations: ManagedOperation[] = [];
	const acquisitions: string[] = [];
	const cancelledAcquisitions: string[] = [];
	const cancelledEffects: string[] = [];
	const navigation: { readonly selected: string | undefined; choice: ManagedNavigation["choice"] } = {
		choice: undefined,
		get selected() {
			return this.choice?.id;
		},
	};
	const endings = new ChangeEndings((error) => {
		throw error;
	});
	const session = {
		current,
		subscribe: () => () => {},
		onActivity: () => () => {},
		access: { status: "active" },
		pending,
		pendingOperations: operations,
		recoverable: pending,
		effects: {
			roomStandingPending: () => false,
			standing: (_name: string, _target: string | null, accepted: string | null) => accepted,
			cancelledConversations: cancelledEffects,
			onEnded: (listener: Parameters<ChangeEndings["listen"]>[0]) => endings.listen(listener),
			copies: { read: () => () => {} },
			copyArrived: () => {},
		},
		actions: { pending: acquisitions, recoverable: acquisitions, cancelledConversations: cancelledAcquisitions },
		openings: { destination: null },
		navigation,
		drafts: {
			stage: (id: string, text: string) => {
				staged = text;
				if (held.has(id)) held.set(id, text);
				marks.moved(id, text);
			},
			value: (id: string, accepted: string) => held.get(id) ?? staged ?? accepted,
			text: (id: string) =>
				held.get(id) ?? staged ?? current.intent.conversations.find((row) => row.id === id)?.draft ?? "",
			sync() {},
			marks,
			restored: (id: string, returned: Given) => marks.add(id, returned),
			retire: () => {
				staged = undefined;
			},
			// As the session's drafts do, it empties only a draft the session holds.
			copyArrived: (id: string, operation: string) => {
				if (!current.intent.conversations.some((row) => row.id === store.draftConv(id))) return null;
				const left = marks.without(id, session.drafts.text(id), operation);
				if (left == null) return null;
				marks.remove(id, operation);
				held.set(id, left);
				marks.moved(id, left);
				return left;
			},
		},
	} as unknown as ManagedRoomsSession;
	const files = presentationFiles(page.projection, () => null);
	const projection = new ManagedProjection(page, session, files, () => {}, () => {});
	const apply = () => {
		current.revision = String(Number(current.revision) + 1);
		projection.apply();
	};
	const selected = () => {
		const row = store.activeConv(page.projection);
		if (row == null || row.type === "directory") throw new Error("selected managed conversation missing");
		return row;
	};
	const close = () => {
		files.close();
		for (const row of [...page.projection.get().convs.values()]) store.forgetConv(page.projection, row.key);
	};
	projection.apply();
	return {
		page,
		pending,
		operations,
		acquisitions,
		cancelledAcquisitions,
		cancelledEffects,
		navigation,
		current,
		projection,
		apply,
		/** The session's verdict on `id`, whose receipt it no longer holds. */
		end: (id: string, verdict: ReceiptVerdict, words?: SentWords) =>
			endings.end(id, verdict === "not-sent" ? { verdict, words } : { verdict }),
		selected,
		/** The draft `id` holds `words`, the change `operation`'s, given back. */
		restored: (id: string, operation: string, words: string) => {
			held.set(id, words);
			marks.add(id, given(operation, words));
		},
		/** What the composer's notice lines say of the selected conversation's box. */
		notice: () => {
			const row = selected();
			const said = readReturned(
				marks,
				row.persistId,
				marks.marks(row.persistId),
				store.draftFor(page.projection, row.key),
			)?.said;
			return said == null ? [] : [said];
		},
		close,
		stage: (text: string) => {
			staged = text;
		},
		/** The message the session keeps, as this page last staged it. */
		staged: () => staged,
	};
}
