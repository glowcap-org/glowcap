// Presentation fixtures exercise managed intent and activity without a Host.
import type {
	ConversationIntent,
	DirectIntent,
	RoomIntent,
	WorkspaceSnapshot,
} from "../../../../web/ui/session/model.ts";
import type { RoomsSession } from "../../../../web/ui/session/session.ts";
import type { SessionOperation } from "../../../../web/ui/session/changes/operation.ts";
import type { SessionNavigation } from "../../../../web/ui/session/workspace/navigation.ts";
import { StateWriter } from "../../../../web/ui/session/state_writer.ts";
import type { EndingListener } from "../../../../web/ui/session/changes/effects.ts";
import { type ReceiptVerdict, verdictRefusal } from "../../../../web/ui/session/changes/effects_link.ts";
import { presentationFiles } from "../../../../web/ui/session/lines/files.ts";
import { RoomsTab } from "../../../../web/ui/session/tab.ts";
import * as state from "../../../../web/ui/state/all.ts";

export function room(): RoomIntent {
	return {
		kind: "room",
		id: "conversation",
		directory: "directory",
		name: "garden",
		access: "room-access",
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
	const tab = new RoomsTab();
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
	const operations: SessionOperation[] = [];
	const acquisitions: string[] = [];
	const cancelledAcquisitions: string[] = [];
	const cancelledEffects: string[] = [];
	const navigation: { readonly selected: string | undefined; choice: SessionNavigation["choice"] } = {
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
		requests: { pending: acquisitions, recoverable: acquisitions, cancelledConversations: cancelledAcquisitions },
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
	const files = presentationFiles(tab.store);
	const projection = new StateWriter(
		tab,
		session as unknown as RoomsSession,
		files,
		() => {},
		() => {},
	);
	const apply = () => {
		current.revision = String(Number(current.revision) + 1);
		projection.apply();
	};
	const selected = () => {
		const row = state.activeConv(tab.store);
		if (row == null || row.type === "directory") throw new Error("selected managed conversation missing");
		return row;
	};
	const close = () => {
		files.close();
		for (const row of [...tab.store.get().convs.values()]) state.forgetConv(tab.store, row.key);
	};
	projection.apply();
	return {
		tab,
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
		withdraw: (freshness: RoomsSession["freshness"], withdrawn = false) => {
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
