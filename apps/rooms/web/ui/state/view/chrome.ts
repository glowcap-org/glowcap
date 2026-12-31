// The page around the conversation: which panels are open, what the foot says,
// and what the join card is holding.
//
// None of this is the conversation, and that is the point of keeping it apart.
// A phone and a wide screen disagree about what "show the rooms list" means, so
// the verbs here answer for the layout in force rather than making every
// control know which one it is on.

import type { OpenOrigin } from "../open_session.ts";
import type { DirId } from "../../rust/directory_id.ts";
import type { Theme } from "./view_state.ts";
import { type AttachmentView, type ViewerDirection } from "../chat/conversation.ts";
import type { DiagnosticRow } from "../../../../lib/operator/server_rows.ts";
import type { ListenerRow } from "../../../../lib/operator/server_rows.ts";
import type { PeeringState, RoomsOperatorState, TracePublishState } from "../operations/capabilities.ts";
import type { BridgeGateway } from "../../../../lib/bridge/gateway.ts";
import type { OperationsCapability } from "../../../../lib/generated/application_data.ts";
import type { ToastKind, ToastNotice } from "./toast.ts";
import type { ArchiveTargetView } from "../chat/archive_model.ts";
import { presentedKind } from "../chat/media.ts";
import { roomsErrorIn, SESSION_STATE_UNREADABLE } from "../../../../lib/error_codes.ts";
import { type HelpTab, type NameAsk, type RoomsServerView, type RoomsStore, type State } from "../store.ts";
import { activeConv, forgetConv, getConv, nextStandingKey, offScreen } from "../chat/convs.ts";
import { markRead } from "../chat/items.ts";
import { closeLayer, type ConversationPane, openLayer } from "./layers.ts";

/** How many notices the stack will hold. Past this one is dropped so a looping
 * failure cannot bury the page. */
const MAX_TOASTS = 5;

/** Put a notice on the stack. Several may be up. A new one takes the top and
 * the others move down. One that repeats stays where it stands, so a reader on
 * it keeps their place, and is raised again: it is read out and its time
 * starts over. A full stack drops the success raised longest ago, and takes no
 * success that would cost it a failure or a warning. */
export function toast(store: RoomsStore, kind: ToastKind, text: string): void {
	const standing = store.get().toasts;
	const raised = store.allocToastId();
	const repeats = (one: ToastNotice) => one.kind === kind && one.text === text;
	if (standing.some(repeats)) {
		store.set({ toasts: standing.map((one) => repeats(one) ? { ...one, raised } : one) });
		return;
	}
	const successes = standing.filter((one) => one.kind === "success");
	if (standing.length >= MAX_TOASTS && successes.length === 0 && kind === "success") return;
	const oldest = Math.min(...(successes.length > 0 ? successes : standing).map((one) => one.raised));
	const kept = standing.length < MAX_TOASTS ? standing : standing.filter((one) => one.raised !== oldest);
	store.set({ toasts: [{ id: raised, kind, text, raised }, ...kept] });
}

/** Ask for a Rooms server on behalf of an act that needs one, with the page
 * address the act picks up at after the reload, or null for here, and `lead`,
 * the ask's own words for what the act needs a server for. */
export function askServer(store: RoomsStore, resume: string | null, lead: string): void {
	store.set({ serverAsk: { resume, lead } });
}

/** The gate before an act that needs a Rooms server. Answers the server, or
 * asks the page for one on the act's behalf with `lead` and answers null, and
 * the act goes no further, so nothing it would have done is done before the
 * server exists. `resume` names the address the act picks up at after the
 * reload a chosen server takes, or null for the page as it stands. It is read
 * only when the ask is made, so an act with a server pays nothing for it. */
export function serverOrAsk(
	store: RoomsStore,
	lead: string,
	resume: () => string | null,
): RoomsServerView | null {
	const server = store.get().server;
	if (server == null) askServer(store, resume(), lead);
	return server;
}

export function dismissServerAsk(store: RoomsStore): void {
	if (store.get().serverAsk != null) store.set({ serverAsk: null });
}

/** Ask for a name on behalf of an act that needs one in a directory. Answers
 * whether one was taken. The act giving up through `signal` takes the question
 * away, and so does another act's question. */
export function askName(
	store: RoomsStore,
	ask: Omit<NameAsk, "named" | "dismissed">,
	signal?: AbortSignal,
): Promise<boolean> {
	store.get().nameAsk?.dismissed();
	return new Promise((resolve) => {
		const end = (taken: boolean) => {
			signal?.removeEventListener("abort", dismissed);
			if (store.get().nameAsk === mine) store.set({ nameAsk: null });
			resolve(taken);
		};
		const dismissed = () => end(false);
		const mine: NameAsk = { ...ask, named: () => end(true), dismissed };
		store.set({ nameAsk: mine });
		signal?.addEventListener("abort", dismissed, { once: true });
		if (signal?.aborted) dismissed();
	});
}

/** Take one notice off, by the id it was given. Unknown ids are a no-op so a
 * timer and a press can race without the second one inventing a failure. */
export function dismissToast(store: RoomsStore, id: number): void {
	const toasts = store.get().toasts;
	if (!toasts.some((notice) => notice.id === id)) return;
	store.set({ toasts: toasts.filter((notice) => notice.id !== id) });
}
/** The name `dir` granted, or empty when it has granted none. */
export function dirNick(store: RoomsStore, dir: DirId): string {
	return store.get().dirs.get(dir)?.nick ?? "";
}

/** The exact name a reconstructed connection should ask this directory for. */
export function requestedDirNick(store: RoomsStore, dir: DirId): string {
	return store.get().dirs.get(dir)?.requestedNick ?? "";
}
/** Keep that opening this browser's saved session failed with `error`, when
 * it arose from this browser's own saved session and its code says this
 * version can't read what is saved. A session attached elsewhere that can't
 * read its own says so as any refusal of it does. */
export function noteSessionOpenFailure(store: RoomsStore, error: unknown, origin: OpenOrigin): void {
	if (origin === "this-browser" && roomsErrorIn(error)?.code === SESSION_STATE_UNREADABLE) {
		store.set({ savedSessionUnreadable: true });
	}
}

/** Open the card about the conversation on screen. Nothing happens with none.
 * A directory's own conversation opens the directory's card.
 *
 * `leaving` opens it already asking to leave: the title's mark uses that
 * so the question lives in this card rather than acting from the header. The
 * about pane is the one that holds Leave, so asking always opens there. */
export function openConversationCard(
	store: RoomsStore,
	pane: ConversationPane = "about",
	leaving = false,
): void {
	const conv = activeConv(store);
	if (conv == null) return;
	openLayer(
		store,
		conv.type === "directory" ? { kind: "directory", dir: conv.dir, leaving } : {
			kind: "conversation",
			pane: leaving ? "about" : pane,
			leaving,
			request: store.nextCardRequest(),
		},
	);
}

/** End the directory view without leaving the directory.
 *
 * `/leave` puts this view away: the session and the name stay, and a room or
 * direct line still open comes forward, or the join card if none is. The
 * title's mark asks to give the directory back, which is a different act. */
export function dismissDirectoryView(store: RoomsStore, key: string): void {
	if (getConv(store, key)?.type !== "directory") return;
	const wasReading = store.get().activeKey === key;
	forgetConv(store, key);
	if (!wasReading) return;
	closeLayer(store, "directory");
	const next = nextStandingKey(store.get().convs);
	if (next === undefined) showJoinCard(store);
	else switchTo(store, next);
}

export function setTheme(store: RoomsStore, theme: Theme): void {
	store.set({ theme });
}

export function setNotify(store: RoomsStore, notifyOn: boolean): void {
	store.set({ notifyOn });
}

/** Which Settings panel is selected, remembered on this device so the dialog
 * reopens where the reader was. */
export function setSettingsTab(store: RoomsStore, settingsTab: State["settingsTab"]): void {
	store.set({ settingsTab });
}

/** Open Help over whatever is on screen, on `tab` or the one it stood on. */
export function openHelp(store: RoomsStore, tab?: HelpTab): void {
	if (tab !== undefined) setHelpTab(store, tab);
	openLayer(store, { kind: "help" });
}

/** Which Help tab the reader stood on last, so Help reopens where they were. */
export function setHelpTab(store: RoomsStore, helpTab: HelpTab): void {
	store.set({ helpTab });
}

/** Which operations pane the reader stood on last, remembered on this
 * device so /ops lands where they were. */
export function setOpsPane(store: RoomsStore, opsPane: OperationsCapability): void {
	store.set({ opsPane });
}

/** Reflect archive connection state without retaining its bearer authority in
 * the presentation store. A state said again keeps its object, so a list read
 * from that archive stands. */
export function setArchiveTarget(store: RoomsStore, archiveTarget: ArchiveTargetView): void {
	const standing = store.get().archiveTarget;
	if (
		standing.kind === archiveTarget.kind && standing.status === archiveTarget.status &&
		standing.error === archiveTarget.error
	) return;
	store.set({ archiveTarget });
}

export function setDiagnostics(store: RoomsStore, diagnostics: readonly DiagnosticRow[] | null): void {
	store.set({ diagnostics });
}

export function setListeners(store: RoomsStore, listeners: readonly ListenerRow[] | null): void {
	store.set({ listeners });
}

/** The gateway's loaded connection and lease inventory. */
export function setIrcGateway(store: RoomsStore, irc: BridgeGateway | null): void {
	store.set({ irc });
}

export function setRoomsOperator(store: RoomsStore, operator: RoomsOperatorState | null): void {
	store.set({ operator });
}

/** Record the directory one held operations capability governs. */
export function setOpsDirectory(store: RoomsStore, cap: OperationsCapability, dir: DirId | null): void {
	const was = store.get().opsDirs;
	if ((was[cap] ?? null) === dir) return;
	const next = { ...was };
	if (dir == null) delete next[cap];
	else next[cap] = dir;
	store.set({ opsDirs: next });
}

/** Record why a capability's newest read was refused, or "" once one lands. */
export function setOpsRefused(store: RoomsStore, cap: OperationsCapability, why: string): void {
	const was = store.get().opsRefused;
	if ((was[cap] ?? "") === why) return;
	const next = { ...was };
	if (why === "") delete next[cap];
	else next[cap] = why;
	store.set({ opsRefused: next });
}

/** Loaded publication state. */
export function setPeering(store: RoomsStore, peering: PeeringState | null): void {
	store.set({ peering });
}

/** Loaded trace connectivity and publication state. */
export function setTracePublish(store: RoomsStore, trace: TracePublishState | null): void {
	store.set({ trace });
}

/** Open one posted file full-screen, over everything. */
export function openViewer(store: RoomsStore, key: string, id: number): void {
	store.set({ viewing: { key, id } });
}

export function closeViewer(store: RoomsStore): void {
	if (store.get().viewing !== null) store.set({ viewing: null });
}

/** Move to the adjacent picture in this conversation's message order.
 *
 * The conversation owns the order, not the gallery that happened to draw a
 * subset of it. Non-image attachments do not enter that order, and reaching an
 * end is a no-op rather than an implicit jump across the conversation. Returns
 * the newly selected image so the network edge can fetch it when necessary. */
export function stepViewer(store: RoomsStore, direction: ViewerDirection): AttachmentView | null {
	const state = store.get();
	const viewing = state.viewing;
	if (viewing === null) return null;
	const history = state.histories.get(viewing.key) ?? [];
	if (state.convs.get(viewing.key) === undefined) return null;

	let previous: AttachmentView | null = null;
	let found = false;
	for (const item of history) {
		// A withdrawn line's bubble hides its pictures, so the arrows
		// must not step onto them either: the walk and the log describe one
		// conversation.
		if (item.kind !== "chat" || item.attachments === undefined || item.withdrawn === true) continue;
		for (const file of item.attachments) {
			if (file.id === viewing.id) {
				if (direction === "previous") {
					if (previous != null) store.set({ viewing: { key: viewing.key, id: previous.id } });
					return previous;
				}
				found = true;
				continue;
			}
			if (presentedKind(file) !== "image" && file.preview !== "deferred") continue;
			if (found) {
				store.set({ viewing: { key: viewing.key, id: file.id } });
				return file;
			}
			previous = file;
		}
	}
	return null;
}

/** The file the viewer is showing, read live from its line so a fetch landing
 * while it is open reaches it. Null when nothing is open, or when the line it
 * named has gone. */
export function viewedAttachment(
	snapshot: Readonly<Pick<State, "viewing" | "histories">>,
): AttachmentView | null {
	const viewing = snapshot.viewing;
	if (viewing === null) return null;
	const history = snapshot.histories.get(viewing.key) ?? [];
	for (const item of history) {
		if (item.kind !== "chat") continue;
		const attachment = item.attachments?.find((file) => file.id === viewing.id);
		if (attachment !== undefined) return attachment;
	}
	return null;
}

/** Show or hide the rooms list, whichever thing that is on the layout in force.
 *
 * The wide layout collapses a column and keeps it collapsed. The narrow one
 * shows a screen any navigation dismisses. Each writes its own field and reads
 * its own field, so crossing the breakpoint shows the other layout its own last
 * answer rather than a translation of this one's, and nothing has to be
 * repaired at the crossing. */
export function showRail(store: RoomsStore, shown: boolean): void {
	const state = store.get();
	store.set(
		state.mobile ? { listScreen: shown, rosterSheet: shown ? false : state.rosterSheet } : { railOpen: shown },
	);
}

/** Whether the rooms list is on screen, on the layout in force. */
export function railShown(state: Pick<State, "mobile" | "listScreen" | "railOpen">): boolean {
	return state.mobile ? state.listScreen : state.railOpen;
}

/** Show or hide the roster, the same way. */
export function showRoster(store: RoomsStore, shown: boolean): void {
	store.set(store.get().mobile ? { rosterSheet: shown } : { rosterOpen: shown });
}

/** Dismiss the narrow layout's roster sheet, whatever the layout. Navigation
 * does this. It is not a preference and has no wide-layout meaning. */
export function closeRosterSheet(store: RoomsStore): void {
	if (store.get().rosterSheet) store.set({ rosterSheet: false });
}

/** Put a conversation on screen, and nothing else.
 *
 * Which conversation is open and whether the rail is open are two facts, and
 * only this one belongs to where a reader is standing: an address, a shared
 * link, or the browser's back button decides the conversation and must leave
 * the chrome exactly as the reader left it. A *press* means more than that;
 * `switchTo` adds those effects. */
export function showConv(store: RoomsStore, key: string): void {
	if (!store.get().convs.has(key)) return;
	store.set({ activeKey: key });
	markRead(store, key);
}

/** Pressing a conversation: show it, and dismiss the phone's overlays the
 * press was made through. On a wide layout those fields are not
 * read. */
export function switchTo(store: RoomsStore, key: string): void {
	if (!store.get().convs.has(key)) return;
	showConv(store, key);
	store.set({ listScreen: false, rosterSheet: false });
}

/** Nothing selected, and no card left up about what was. The join card is the
 * conversation column standing empty, so this is the selection half of
 * `showJoinCard` for a caller that must not move the chrome. */
export function clearConv(store: RoomsStore): void {
	store.set(offScreen(store.get()));
}

/** Back to the state the page opens in: the join card up, with nothing selected
 * behind it. Everything that only means something inside a conversation is
 * derived from `activeKey`, so this one field is the whole of it. */
export function showJoinCard(store: RoomsStore): void {
	clearConv(store);
	store.set({ listScreen: false, rosterSheet: false });
}
