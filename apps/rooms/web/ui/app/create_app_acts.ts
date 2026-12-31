// What a press can do before or without an open session: presentation,
// navigation, and which session this tab answers to.

import { notificationsBlocked, notificationsUnsupported } from "../../../lib/text/attached.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import * as state from "../state/all.ts";
import * as places from "./places.ts";
import { addFiles } from "../chat/composer/files.ts";
import { draftPreviewRequests } from "../chat/composer/previews.ts";
import { recordWorkspaceChoice, workspaceChosen } from "../session/workspace/workspace_choice.ts";
import { attachedSessionFailureText } from "../session/link/attached_failure.ts";
import type { RoomsTabParts } from "../session/tab.ts";
import type { AppActs } from "../state/app_acts.ts";
import { coverForReload, finishCommittedMove, finishCoveredReload, uncoverReload } from "../browser/opening_screen.ts";
import type { RoomsSession } from "../session/session.ts";
import { requestBrowserDataDeletion } from "./browser_data.ts";
import { pagePath } from "../browser/base_path.ts";
import { addressAt } from "../state/route_address.ts";
import { serverInUse } from "../server/server_choice.ts";
import type { RoomsStore } from "../state/store.ts";
import { roomsErrorIn, SESSION_STATE_UNREADABLE } from "../../../lib/error_codes.ts";

async function toggleNotify(store: RoomsStore): Promise<string | null> {
	const { notifyOn } = store.get();
	if (notifyOn) {
		state.setNotify(store, false);
		return null;
	}
	if (!("Notification" in globalThis)) {
		return notificationsUnsupported;
	}
	let permitted = Notification.permission;
	if (permitted === "default") permitted = await Notification.requestPermission();
	if (permitted !== "granted") {
		return notificationsBlocked;
	}
	state.setNotify(store, true);
	return null;
}

export function createAppActs(
	tab: RoomsTabParts,
	navigate: (path: string) => void,
	addressOfActive: () => string,
	openLocalWorkspace: () => Promise<{ session: RoomsSession }>,
): AppActs {
	const backToRooms = <A extends unknown[]>(act: (...args: A) => void) => (...args: A): void => {
		act(...args);
		if (pagePath().startsWith("/ops")) queueMicrotask(() => navigate(addressOfActive()));
	};
	const store = tab.store;
	let conversationGesture = 0;
	const previews = draftPreviewRequests(store);
	const sessionToReload = async () => {
		return tab.session ?? (await openLocalWorkspace()).session;
	};
	// A move commits when its selection lands. A failure before that point is
	// the move's own and the page stays. After it, the page leaves. The tab's
	// choice is the one step the browser can refuse, so it is recorded first
	// and put back when the selection does not land.
	const moveTo = async (uri: string | null, chosen: boolean, toFront: boolean): Promise<string> => {
		coverForReload();
		let session: RoomsSession;
		try {
			session = await sessionToReload();
			const was = workspaceChosen();
			const refused = recordWorkspaceChoice(chosen);
			if (refused != null) throw refused;
			try {
				await session.selectWorkspace(uri);
			} catch (error) {
				// tolerant: the browser kept this key a moment ago, and a refusal
				// here leaves only which screen the next load opens on.
				recordWorkspaceChoice(was);
				throw error;
			}
		} catch (error) {
			uncoverReload();
			return setupRefusal(store, error, uri);
		}
		await finishCommittedMove(() => session.close(), toFront);
		return "";
	};
	const selectLocal = (chosen: boolean) => moveTo(null, chosen, !chosen);
	return {
		showRail: (shown) => state.showRail(store, shown),
		reachFor: backToRooms((act) => places.reachFor(tab, act)),
		showJoinCard: backToRooms(() => {
			tab.session?.openings.dismiss();
			state.showJoinCard(store);
		}),
		aboutDirectory: (dir, leaving = false) => state.openLayer(store, { kind: "directory", dir, leaving }),
		showDirectory: backToRooms((dir) => places.showDirectory(tab, dir)),
		aboutMember: (about) => state.openLayer(store, { kind: "member", about }),
		aboutConversation: (pane, askingLeave) => state.openConversationCard(store, pane, askingLeave),
		showError: (detail) => state.openLayer(store, { kind: "error", ...detail }),
		closeLayer: (kind) => state.closeLayer(store, kind),
		toast: (kind, text) => state.toast(store, kind, text),
		showRoster: (shown) => state.showRoster(store, shown),
		toggleNotify: () => toggleNotify(store),
		openSettings: () => state.openLayer(store, { kind: "settings" }),
		setSettingsTab: (tab) => state.setSettingsTab(store, tab),
		setTheme: (theme) => state.setTheme(store, theme),
		openHelp: (tab) => state.openHelp(store, tab),
		setHelpTab: (tab) => state.setHelpTab(store, tab),
		openOperations: () => {
			tab.session?.openings.dismiss();
			state.closeLayers(store);
			navigate("/ops");
		},
		showActiveConversation: async (selection) => {
			const gesture = ++conversationGesture;
			const arrival = globalThis.history?.state?.key;
			const kept = places.keepsTyped(tab);
			try {
				if (await selection === false) return;
			} catch (error) {
				state.toast(store, "failure", refusalText(error));
				return;
			}
			// The operation retains its receipt, but a newer gesture or browser
			// arrival owns navigation. Acknowledgment must not reopen its view.
			if (gesture !== conversationGesture || arrival !== globalThis.history?.state?.key) return;
			const address = addressOfActive();
			// Acknowledging the visible conversation is not a fresh route act.
			// Re-entering the directory route would cancel its pending room lookup.
			if (
				address !== addressAt({ pathname: pagePath(), search: location.search, hash: location.hash }) && !kept()
			) {
				navigate(address);
			}
		},
		cancelConversationOpening: () => {
			conversationGesture++;
			tab.session?.openings.dismiss();
		},
		setOpsPane: (pane) => state.setOpsPane(store, pane),
		changeLine: (id, text, draft) => state.startChange(store, id, text, draft),
		changeFiles: (id, caption, keeping, draft) => state.startRefile(store, id, caption, keeping, draft),
		dropKeptFile: (index, draft) => state.dropKeptFile(store, index, draft),
		addFiles: (files, thread) => addFiles(tab, files, thread),
		removeFile: (index, thread) => {
			const key = store.get().activeKey;
			state.removeDraftFile(store, index, key == null ? null : state.draftKey(key, thread));
		},
		loadPreview: (key, id, service) => previews.load(key, id, service),
		removePreview: (key, id) => state.removeDraftPreview(store, key, id),
		retryPreview: (key, id) => state.retryDraftPreview(store, key, id),
		closeViewer: () => state.closeViewer(store),
		editJoin: (patch) => state.editJoin(store, patch),
		attachRoomsSession: async (uri) => {
			const current = tab.open.getSnapshot();
			if (current.kind === "attached" && current.sturdyref === uri) return "";
			return await moveTo(uri, true, false);
		},
		useLocalRoomsSession: () => selectLocal(true),
		server: serverInUse,
		serverHeld: () => tab.session != null,
		leaveRoomsSession: () => selectLocal(false),
		open: tab.open,
		deleteBrowserData: () => {
			const refused = requestBrowserDataDeletion();
			if (refused != null) return Promise.resolve(refusalText(refused));
			coverForReload();
			finishCoveredReload(true);
			return Promise.resolve("");
		},
	};
}
/** What setup says when an act that opens a session fails with `error`, on
 * the way to `link` when the act has one. Saved data this version can't read
 * is said once, by setup's own notice beside the way out, so a failure the
 * page holds as that fact says nothing here. */
export function setupRefusal(store: RoomsStore, error: unknown, link: string | null = null): string {
	if (store.get().savedSessionUnreadable && roomsErrorIn(error)?.code === SESSION_STATE_UNREADABLE) return "";
	return attachedSessionFailureText(error, store.get().server, link);
}
