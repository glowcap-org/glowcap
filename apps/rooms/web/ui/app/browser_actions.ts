// Construct the browser-owned controller: presentation, navigation, and which
// session this tab answers to.

import { notificationsBlocked, notificationsUnsupported } from "../../../lib/text/attached.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import * as store from "../store.ts";
import * as places from "./places.ts";
import { addFiles } from "../composer/files.ts";
import { draftPreviewRequests } from "../composer/previews.ts";
import { recordWorkspaceChoice, workspaceChosen } from "../rooms/workspace_choice.ts";
import { attachedSessionFailureText } from "../session/attached_failure.ts";
import type { RoomsPageContext } from "../page.ts";
import type { RoomsBrowserController } from "../controller/browser.ts";
import { coverForReload, finishCommittedMove, finishCoveredReload, uncoverReload } from "../browser/opening_screen.ts";
import type { ManagedRoomsSession } from "../session/managed/session.ts";
import { requestBrowserDataDeletion } from "./browser_data.ts";
import { pagePath } from "../browser/base_path.ts";
import { addressAt } from "../rooms/route_address.ts";
import { serverInUse } from "../server/server_choice.ts";
import type { PageProjection } from "../store/projection.ts";
import { roomsErrorIn, SESSION_STATE_UNREADABLE } from "../../../lib/error_codes.ts";

async function toggleNotify(projection: PageProjection): Promise<string | null> {
	const { notifyOn } = projection.get();
	if (notifyOn) {
		store.setNotify(projection, false);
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
	store.setNotify(projection, true);
	return null;
}

export function createRoomsBrowserController(
	page: RoomsPageContext,
	navigate: (path: string) => void,
	addressOfActive: () => string,
	openLocalWorkspace: () => Promise<{ session: ManagedRoomsSession }>,
): RoomsBrowserController {
	const backToRooms = <A extends unknown[]>(act: (...args: A) => void) => (...args: A): void => {
		act(...args);
		if (pagePath().startsWith("/ops")) queueMicrotask(() => navigate(addressOfActive()));
	};
	const projection = page.projection;
	let conversationGesture = 0;
	const previews = draftPreviewRequests(projection);
	const managed = async () => {
		return page.managedSession ?? (await openLocalWorkspace()).session;
	};
	// A move commits when its selection lands. A failure before that point is
	// the move's own and the page stays. After it, the page leaves. The tab's
	// choice is the one step the browser can refuse, so it is recorded first
	// and put back when the selection does not land.
	const moveTo = async (uri: string | null, chosen: boolean, toFront: boolean): Promise<string> => {
		coverForReload();
		let session: ManagedRoomsSession;
		try {
			session = await managed();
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
			return setupRefusal(projection, error, uri);
		}
		await finishCommittedMove(() => session.close(), toFront);
		return "";
	};
	const selectLocal = (chosen: boolean) => moveTo(null, chosen, !chosen);
	return {
		showRail: (shown) => store.showRail(projection, shown),
		reachFor: backToRooms((act) => places.reachFor(page, act)),
		showJoinCard: backToRooms(() => {
			page.managedSession?.openings.dismiss();
			store.showJoinCard(projection);
		}),
		aboutDirectory: (dir, leaving = false) => store.openLayer(projection, { kind: "directory", dir, leaving }),
		showDirectory: backToRooms((dir) => places.showDirectory(page, dir)),
		aboutMember: (about) => store.openLayer(projection, { kind: "member", about }),
		aboutConversation: (pane, askingLeave) => store.openConversationCard(projection, pane, askingLeave),
		showError: (detail) => store.openLayer(projection, { kind: "error", ...detail }),
		closeLayer: (kind) => store.closeLayer(projection, kind),
		toast: (kind, text) => store.toast(projection, kind, text),
		showRoster: (shown) => store.showRoster(projection, shown),
		toggleNotify: () => toggleNotify(projection),
		openSettings: () => store.openLayer(projection, { kind: "settings" }),
		setSettingsTab: (tab) => store.setSettingsTab(projection, tab),
		setTheme: (theme) => store.setTheme(projection, theme),
		openHelp: (tab) => store.openHelp(projection, tab),
		setHelpTab: (tab) => store.setHelpTab(projection, tab),
		openOperations: () => {
			page.managedSession?.openings.dismiss();
			store.closeLayers(projection);
			navigate("/ops");
		},
		showActiveConversation: async (selection) => {
			const gesture = ++conversationGesture;
			const arrival = globalThis.history?.state?.key;
			const kept = places.keepsTyped(page);
			try {
				if (await selection === false) return;
			} catch (error) {
				store.toast(projection, "failure", refusalText(error));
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
			page.managedSession?.openings.dismiss();
		},
		setOpsPane: (pane) => store.setOpsPane(projection, pane),
		changeLine: (id, text, draft) => store.startChange(projection, id, text, draft),
		changeFiles: (id, caption, keeping, draft) => store.startRefile(projection, id, caption, keeping, draft),
		dropKeptFile: (index, draft) => store.dropKeptFile(projection, index, draft),
		addFiles: (files, thread) => addFiles(page, files, thread),
		removeFile: (index, thread) => {
			const key = projection.get().activeKey;
			store.removeDraftFile(projection, index, key == null ? null : store.draftKey(key, thread));
		},
		loadPreview: (key, id, service) => previews.load(key, id, service),
		removePreview: (key, id) => store.removeDraftPreview(projection, key, id),
		retryPreview: (key, id) => store.retryDraftPreview(projection, key, id),
		closeViewer: () => store.closeViewer(projection),
		editJoin: (patch) => store.editJoin(projection, patch),
		attachRoomsSession: async (uri) => {
			const current = page.controllerSelection.getSnapshot();
			if (current.kind === "attached" && current.sturdyref === uri) return "";
			return await moveTo(uri, true, false);
		},
		useLocalRoomsSession: () => selectLocal(true),
		server: serverInUse,
		serverHeld: () => page.managedSession != null,
		leaveRoomsSession: () => selectLocal(false),
		controllerSelection: page.controllerSelection,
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
export function setupRefusal(projection: PageProjection, error: unknown, link: string | null = null): string {
	if (projection.get().savedSessionUnreadable && roomsErrorIn(error)?.code === SESSION_STATE_UNREADABLE) return "";
	return attachedSessionFailureText(error, projection.get().server, link);
}
