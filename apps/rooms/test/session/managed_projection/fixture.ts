// Presentation fixtures exercise managed intent and activity without a Host.
import type {
	ConversationIntent,
	DirectIntent,
	RoomIntent,
	WorkspaceSnapshot,
} from "../../../web/ui/session/managed/model.ts";
import type { ManagedRoomsSession } from "../../../web/ui/session/managed/session.ts";
import type { ManagedOperation } from "../../../web/ui/session/managed/changes/operation.ts";
import type { ManagedNavigation } from "../../../web/ui/session/managed/navigation.ts";
import { ManagedProjection } from "../../../web/ui/session/managed/projection.ts";
import type { EndingListener } from "../../../web/ui/session/managed/changes/effects.ts";
import { type ReceiptVerdict, verdictRefusal } from "../../../web/ui/session/managed/changes/effects_link.ts";
import { presentationFiles } from "../../../web/ui/session/managed/lines/files.ts";
import { RoomsPage } from "../../../web/ui/page.ts";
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
	const endings: EndingListener[] = [];
	const leaves = new Set<string>();
	const session = {
		current: current as WorkspaceSnapshot | null,
		freshness: "current",
		withdrawn: false,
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
			leaving: (id: string) => leaves.has(id),
			onEnded: (listener: EndingListener) => {
				endings.push(listener);
				return () => endings.splice(endings.indexOf(listener), 1);
			},
		},
		actions: { pending: acquisitions, recoverable: acquisitions, cancelledConversations: cancelledAcquisitions },
		openings: { destination: null },
		navigation,
		drafts: {
			stage: (_id: string, text: string) => {
				staged = text;
			},
			sync() {},
			value: (_id: string, accepted: string) => staged ?? accepted,
			holdsAlone: () => false,
			retireAbsent: () => false,
			retire: () => {
				staged = undefined;
			},
		},
	};
	const files = presentationFiles(page.projection);
	const projection = new ManagedProjection(
		page,
		session as unknown as ManagedRoomsSession,
		files,
		() => {},
		() => {},
	);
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
		/** Conversations this page asked to leave. */
		leaves,
		navigation,
		current,
		projection,
		apply,
		/** The session lets this page read nothing more, for good if `withdrawn`,
		 * or closed. */
		withdraw: (freshness: ManagedRoomsSession["freshness"], withdrawn = false) => {
			Object.assign(session, { current: null, freshness, withdrawn });
			projection.apply();
		},
		/** The session's verdict on `id`, whose receipt it no longer holds. */
		end: (id: string, verdict: ReceiptVerdict) => {
			for (const listener of endings) listener(id, verdict, verdictRefusal(verdict));
		},
		selected,
		close,
		stage: (text: string) => {
			staged = text;
		},
	};
}
