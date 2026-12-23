// The page around the conversation: which panels are open, what the foot says,
// and what the join card is holding.
//
// None of this is the conversation, and that is the point of keeping it apart.
// A phone and a wide screen disagree about what "show the rooms list" means, so
// the verbs here answer for the layout in force rather than making every
// control know which one it is on.

import type { Theme } from "../../../lib/view_state.ts";
import { type AttachmentView, type ViewerDirection } from "../conversation.ts";
import type { DiagnosticRow, ListenerRow } from "../../../lib/room/client.ts";
import type { DirId } from "../directory.ts";
import type {
	IrcGatewayState,
	OperatorForgetReceipt,
	PeeringState,
	RoomsOperatorState,
	TracePublishState,
} from "../ops/capabilities.ts";
import type { OperationsCapability } from "../application_data.ts";
import type { ToastKind, ToastNotice } from "../toast.ts";
import type { MemberRef } from "../member_ref.ts";
import type { ArchiveTargetView } from "../archive_model.ts";
import { presentedKind } from "../media.ts";
import { roomsErrorIn, SESSION_STATE_UNREADABLE } from "../../../lib/error_codes.ts";
import type { OpenOrigin } from "../session/managed/open.ts";
import { type HelpTab, type PageProjection, type RoomsServerView, type State } from "./projection.ts";
import { forgetConv, getConv, nextStandingKey } from "./convs.ts";
import { markRead } from "./items.ts";

/** How many notices the stack will hold. Past this one is dropped so a looping
 * failure cannot bury the page. */
const MAX_TOASTS = 5;

/** Put a notice on the stack. Several may be up. A new one takes the top and
 * the others move down. One that repeats stays where it stands, so a reader on
 * it keeps their place, and is raised again: it is read out and its time
 * starts over. A full stack drops the success raised longest ago, and takes no
 * success that would cost it a failure or a warning. */
export function toast(projection: PageProjection, kind: ToastKind, text: string): void {
	const standing = projection.get().toasts;
	const raised = projection.allocToastId();
	const repeats = (one: ToastNotice) => one.kind === kind && one.text === text;
	if (standing.some(repeats)) {
		projection.set({ toasts: standing.map((one) => repeats(one) ? { ...one, raised } : one) });
		return;
	}
	const successes = standing.filter((one) => one.kind === "success");
	if (standing.length >= MAX_TOASTS && successes.length === 0 && kind === "success") return;
	const oldest = Math.min(...(successes.length > 0 ? successes : standing).map((one) => one.raised));
	const kept = standing.length < MAX_TOASTS ? standing : standing.filter((one) => one.raised !== oldest);
	projection.set({ toasts: [{ id: raised, kind, text, raised }, ...kept] });
}

/** Ask for a Rooms server on behalf of an act that needs one, with the page
 * address the act picks up at after the reload, or null for here, and `lead`,
 * the ask's own words for what the act needs a server for. */
export function askServer(projection: PageProjection, resume: string | null, lead: string): void {
	projection.set({ serverAsk: { resume, lead } });
}

/** The gate before an act that needs a Rooms server. Answers the server, or
 * asks the page for one on the act's behalf with `lead` and answers null, and
 * the act goes no further, so nothing it would have done is done before the
 * server exists. `resume` names the address the act picks up at after the
 * reload a chosen server takes, or null for the page as it stands. It is read
 * only when the ask is made, so an act with a server pays nothing for it. */
export function serverOrAsk(
	projection: PageProjection,
	lead: string,
	resume: () => string | null,
): RoomsServerView | null {
	const server = projection.get().server;
	if (server == null) askServer(projection, resume(), lead);
	return server;
}

export function dismissServerAsk(projection: PageProjection): void {
	if (projection.get().serverAsk != null) projection.set({ serverAsk: null });
}

/** Take one notice off, by the id it was given. Unknown ids are a no-op so a
 * timer and a press can race without the second one inventing a failure. */
export function dismissToast(projection: PageProjection, id: number): void {
	const toasts = projection.get().toasts;
	if (!toasts.some((notice) => notice.id === id)) return;
	projection.set({ toasts: toasts.filter((notice) => notice.id !== id) });
}
/** The name `dir` granted, or empty when it has granted none. */
export function dirNick(projection: PageProjection, dir: DirId): string {
	return projection.get().dirs.get(dir)?.nick ?? "";
}

/** The exact name a reconstructed connection should ask this directory for. */
export function requestedDirNick(projection: PageProjection, dir: DirId): string {
	return projection.get().dirs.get(dir)?.requestedNick ?? "";
}
/** Open or close the card describing one directory.
 *
 * `askingLeave` opens it already asking to give the directory back: the title's
 * mark uses that so the question lives in this card rather than in a second
 * dialog over it. Closing, or opening without asking, clears the flag. */
export function showAboutDir(projection: PageProjection, dir: DirId | null, askingLeave = false): void {
	projection.set({
		aboutDir: dir,
		aboutDirLeave: dir !== null && askingLeave,
		errorDetail: null,
	});
}

/** Open or close the card describing one person.
 *
 * This does not close the directory card, because the two stand together on
 * purpose: a person's card names the directory that granted their name, that
 * name is a door, and a reader who goes through it has to be able to come back.
 * Everything else that takes the layer still closes this, the same as it closes
 * the others. */
export function showAboutMember(projection: PageProjection, about: MemberRef | null): void {
	projection.set({ aboutMember: about, errorDetail: null });
}

/** Open the card that holds the rest of a long refusal. */
export function showErrorDetail(projection: PageProjection, detail: { title: string; text: string }): void {
	projection.set({ errorDetail: detail });
}

/** Keep that opening this browser's saved session failed with `error`, when
 * it arose from this browser's own saved session and its code says this
 * version can't read what is saved. A session attached elsewhere that can't
 * read its own says so as any refusal of it does. */
export function noteSessionOpenFailure(projection: PageProjection, error: unknown, origin: OpenOrigin): void {
	if (origin === "this-browser" && roomsErrorIn(error)?.code === SESSION_STATE_UNREADABLE) {
		projection.set({ savedSessionUnreadable: true });
	}
}

/** Put the error card away. */
export function closeErrorDetail(projection: PageProjection): void {
	if (projection.get().errorDetail !== null) projection.set({ errorDetail: null });
}

/** Open the card about the conversation on screen. Nothing happens with none.
 * A directory conversation opens its directory card from the title chip, not
 * this conversation card.
 *
 * `askingLeave` opens it already asking to leave: the title's mark uses that
 * so the question lives in this card rather than acting from the header. The
 * about pane is the one that holds Leave, so asking always opens there. */
export function showAboutConv(
	projection: PageProjection,
	pane: "about" | "bridge" | "capabilities" = "about",
	askingLeave = false,
): void {
	const state = projection.get();
	if (state.activeKey === null) return;
	if (getConv(projection, state.activeKey, state)?.type === "directory") return;
	projection.set({
		aboutConv: true,
		aboutConvPane: askingLeave ? "about" : pane,
		aboutConvRequest: state.aboutConvRequest + 1,
		aboutConvLeave: askingLeave,
		errorDetail: null,
		aboutDir: null,
		aboutDirLeave: false,
		aboutMember: null,
	});
}

/** Put the conversation card away. */
export function closeAboutConv(projection: PageProjection): void {
	const state = projection.get();
	if (state.aboutConv || state.aboutConvLeave) projection.set({ aboutConv: false, aboutConvLeave: false });
}

/** End the directory view without leaving the directory.
 *
 * `/leave` puts this view away: the session and the name stay, and a room or
 * direct line still open comes forward, or the join card if none is. The
 * title's mark asks to give the directory back, which is a different act. */
export function dismissDirectoryView(projection: PageProjection, key: string): void {
	if (getConv(projection, key)?.type !== "directory") return;
	const wasReading = projection.get().activeKey === key;
	forgetConv(projection, key);
	if (!wasReading) return;
	closeAboutConv(projection);
	showAboutDir(projection, null);
	const next = nextStandingKey(projection.get().convs);
	if (next === undefined) showJoinCard(projection);
	else switchTo(projection, next);
}

export function setTheme(projection: PageProjection, theme: Theme): void {
	projection.set({ theme });
}

export function setNotify(projection: PageProjection, notifyOn: boolean): void {
	projection.set({ notifyOn });
}

export function openSettings(projection: PageProjection): void {
	projection.set({
		settingsOpen: true,
		helpOpen: false,
		// The last panel the reader chose, not a reset: the store keeps it and
		// its localStorage twin carries it across reloads.
		settingsTab: projection.get().settingsTab,
		aboutDir: null,
		aboutDirLeave: false,
		aboutMember: null,
		errorDetail: null,
		aboutConv: false,
		aboutConvLeave: false,
	});
}

/** Which Settings panel is selected, remembered on this device so the dialog
 * reopens where the reader was. */
export function setSettingsTab(projection: PageProjection, settingsTab: State["settingsTab"]): void {
	projection.set({ settingsTab });
}

export function closeSettings(projection: PageProjection): void {
	const state = projection.get();
	if (state.settingsOpen || state.helpOpen) {
		projection.set({
			settingsOpen: false,
			helpOpen: false,
			aboutDir: null,
			aboutDirLeave: false,
			aboutMember: null,
			errorDetail: null,
			aboutConv: false,
			aboutConvLeave: false,
		});
	}
}

/** Close Settings beneath the glossary so only one native modal is open. The
 * Settings session stays open so the Settings control stays pressed, and Help's own
 * copy of that title row keeps the Help control on screen, pressed. */
export function openHelp(projection: PageProjection, tab?: HelpTab): void {
	projection.set(tab === undefined ? { helpOpen: true } : { helpOpen: true, helpTab: tab });
}

/** Which Help tab the reader stood on last, so Help reopens where they were. */
export function setHelpTab(projection: PageProjection, helpTab: HelpTab): void {
	projection.set({ helpTab });
}

/** Close Help and nothing else. Settings was never closed beneath it, only
 * held back while Help was the top layer, so a reader who came from Settings
 * is back in Settings and a reader who came from the composer is back in the
 * room. Opening Settings here instead put a reader in a screen they had never
 * asked for. */
export function closeHelp(projection: PageProjection): void {
	projection.set({ helpOpen: false });
}

/** Which operations pane the reader stood on last, remembered on this
 * device so /ops lands where they were. */
export function setOpsPane(projection: PageProjection, opsPane: OperationsCapability): void {
	projection.set({ opsPane });
}

/** Flip whether the selected archive keeps message history. The store field
 * is what the switch draws. The Rust archive behind the session, reached
 * through `session.setKeepHistory`, owns the bytes and does the wiping. */
export function setKeepHistory(projection: PageProjection, keep: boolean): void {
	projection.set({ keepHistory: keep });
}

/** Reflect archive connection state without retaining its bearer authority in
 * the presentation store. A state said again keeps its object, so a list read
 * from that archive stands. */
export function setArchiveTarget(projection: PageProjection, archiveTarget: ArchiveTargetView): void {
	const standing = projection.get().archiveTarget;
	const label = (target: ArchiveTargetView) => target.kind === "peer" ? target.label : null;
	if (
		standing.kind === archiveTarget.kind && standing.status === archiveTarget.status &&
		standing.error === archiveTarget.error && label(standing) === label(archiveTarget)
	) return;
	projection.set({ archiveTarget });
}

/** Replace loaded inventory. Custody intent independently owns possession. */
function patchOpsRows(projection: PageProjection, patch: {
	diagnostics?: readonly DiagnosticRow[] | null;
	listeners?: readonly ListenerRow[] | null;
	irc?: IrcGatewayState | null;
	operator?: RoomsOperatorState | null;
	peering?: PeeringState | null;
	trace?: TracePublishState | null;
}): void {
	projection.set(patch);
}

export function setDiagnostics(projection: PageProjection, diagnostics: readonly DiagnosticRow[] | null): void {
	patchOpsRows(projection, { diagnostics });
}

export function setListeners(projection: PageProjection, listeners: readonly ListenerRow[] | null): void {
	patchOpsRows(projection, { listeners });
}

/** The gateway's loaded connection and lease inventory. */
export function setIrcGateway(projection: PageProjection, irc: IrcGatewayState | null): void {
	patchOpsRows(projection, { irc });
}

export function setRoomsOperator(projection: PageProjection, operator: RoomsOperatorState | null): void {
	patchOpsRows(projection, { operator });
}

export function setOperatorForgetReceipt(
	projection: PageProjection,
	receipt: OperatorForgetReceipt | null,
): void {
	projection.set({ operatorForgetReceipt: receipt });
}

/** Record the directory one held operations capability governs. */
export function setOpsDirectory(projection: PageProjection, cap: OperationsCapability, dir: DirId | null): void {
	const was = projection.get().opsDirs;
	if ((was[cap] ?? null) === dir) return;
	const next = { ...was };
	if (dir == null) delete next[cap];
	else next[cap] = dir;
	projection.set({ opsDirs: next });
}

/** Record why a capability's newest read was refused, or "" once one lands. */
export function setOpsRefused(projection: PageProjection, cap: OperationsCapability, why: string): void {
	const was = projection.get().opsRefused;
	if ((was[cap] ?? "") === why) return;
	const next = { ...was };
	if (why === "") delete next[cap];
	else next[cap] = why;
	projection.set({ opsRefused: next });
}

/** Loaded publication state. */
export function setPeering(projection: PageProjection, peering: PeeringState | null): void {
	patchOpsRows(projection, { peering });
}

/** Loaded trace connectivity and publication state. */
export function setTracePublish(projection: PageProjection, trace: TracePublishState | null): void {
	patchOpsRows(projection, { trace });
}

/** Open one posted file full-screen, over everything. */
export function openViewer(projection: PageProjection, key: string, id: number): void {
	projection.set({ viewing: { key, id } });
}

export function closeViewer(projection: PageProjection): void {
	if (projection.get().viewing !== null) projection.set({ viewing: null });
}

/** Move to the adjacent picture in this conversation's message order.
 *
 * The conversation owns the order, not the gallery that happened to draw a
 * subset of it. Non-image attachments do not enter that order, and reaching an
 * end is a no-op rather than an implicit jump across the conversation. Returns
 * the newly selected image so the network edge can fetch it when necessary. */
export function stepViewer(projection: PageProjection, direction: ViewerDirection): AttachmentView | null {
	const state = projection.get();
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
					if (previous != null) projection.set({ viewing: { key: viewing.key, id: previous.id } });
					return previous;
				}
				found = true;
				continue;
			}
			if (presentedKind(file) !== "image" && file.preview !== "deferred") continue;
			if (found) {
				projection.set({ viewing: { key: viewing.key, id: file.id } });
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
export function showRail(projection: PageProjection, shown: boolean): void {
	const state = projection.get();
	projection.set(
		state.mobile ? { listScreen: shown, rosterSheet: shown ? false : state.rosterSheet } : { railOpen: shown },
	);
}

/** Whether the rooms list is on screen, on the layout in force. */
export function railShown(state: Pick<State, "mobile" | "listScreen" | "railOpen">): boolean {
	return state.mobile ? state.listScreen : state.railOpen;
}

/** Show or hide the roster, the same way. */
export function showRoster(projection: PageProjection, shown: boolean): void {
	projection.set(projection.get().mobile ? { rosterSheet: shown } : { rosterOpen: shown });
}

/** Dismiss the narrow layout's roster sheet, whatever the layout. Navigation
 * does this. It is not a preference and has no wide-layout meaning. */
export function closeRosterSheet(projection: PageProjection): void {
	if (projection.get().rosterSheet) projection.set({ rosterSheet: false });
}

/** Put a conversation on screen, and nothing else.
 *
 * Which conversation is open and whether the rail is open are two facts, and
 * only this one belongs to where a reader is standing: an address, a shared
 * link, or the browser's back button decides the conversation and must leave
 * the chrome exactly as the reader left it. A *press* means more than that;
 * `switchTo` adds those effects. */
export function showConv(projection: PageProjection, key: string): void {
	if (!projection.get().convs.has(key)) return;
	projection.set({ activeKey: key });
	markRead(projection, key);
}

/** Pressing a conversation: show it, and dismiss the phone's overlays the
 * press was made through. On a wide layout those fields are not
 * read. */
export function switchTo(projection: PageProjection, key: string): void {
	if (!projection.get().convs.has(key)) return;
	showConv(projection, key);
	projection.set({ listScreen: false, rosterSheet: false });
}

/** Nothing selected, and no card left up about what was. The join card is the
 * conversation column standing empty, so this is the selection half of
 * `showJoinCard` for a caller that must not move the chrome. */
export function clearConv(projection: PageProjection): void {
	projection.set({ activeKey: null, aboutConv: false, aboutConvLeave: false });
}

/** Back to the state the page opens in: the join card up, with nothing selected
 * behind it. Everything that only means something inside a conversation is
 * derived from `activeKey`, so this one field is the whole of it. */
export function showJoinCard(projection: PageProjection): void {
	clearConv(projection);
	projection.set({ listScreen: false, rosterSheet: false });
}
