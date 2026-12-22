// What was said in a conversation: lines, files, and the unread mark.
//
// The store owns the log and knows nothing about capabilities or object URLs.
// Callers reach these through `store.ts`. History and unread are maps on the
// page projection, not fields on the conversation: a line is not identity.

import { MAX_SCROLLBACK } from "../limits.ts";
import {
	type AttachmentView,
	CAUGHT_UP,
	type ChatItem,
	type HistoryCoordinate,
	holdsUnsent,
	type Item,
	NO_HISTORY,
	type SendState,
	silencedByIgnore,
	type SysAudience,
	type Unread,
} from "../conversation.ts";
import type { Draft, PageProjection, State } from "./projection.ts";
import { draftConv, getConv } from "./convs.ts";
import { detachedDraft } from "./drafts.ts";
import { lineCarried } from "../commands.ts";
import type { LineLink } from "../../../lib/archive/protocol.ts";
import { type LineAct, type LinePlace, outOfMain } from "../../../lib/room/thread_line.ts";

/** Where each line stands in one history, by the three names a line is looked
 * up by: this tab's own id, the room's line id, and the archive coordinate.
 *
 * Built once per history array and kept beside it, keyed on the array itself,
 * so it dies with the array it describes and a write can never leave a stale
 * index behind. Every history write already copies the array, so building
 * the index costs the same order as the write. Every lookup after it is a map
 * read instead of a scan over up to `MAX_SCROLLBACK` lines. */
interface LineIndex {
	readonly byId: ReadonlyMap<number, number>;
	readonly byLineId: ReadonlyMap<number, number>;
	readonly byCoordinate: ReadonlyMap<string, number>;
}

const indexes = new WeakMap<readonly Item[], LineIndex>();

function lineIndexOf(history: readonly Item[]): LineIndex {
	const known = indexes.get(history);
	if (known !== undefined) return known;
	const byId = new Map<number, number>();
	const byLineId = new Map<number, number>();
	const byCoordinate = new Map<string, number>();
	for (let at = 0; at < history.length; at++) {
		const item = history[at];
		byId.set(item.id, at);
		if (item.kind !== "chat") continue;
		if (item.lineId != null) byLineId.set(item.lineId, at);
		if (item.history != null) byCoordinate.set(historyCoordinateKey(item.history), at);
	}
	const built = { byId, byLineId, byCoordinate };
	indexes.set(history, built);
	return built;
}

/** The position of the line this tab calls `id`, or -1. */
function linePosition(history: readonly Item[], id: number): number {
	return lineIndexOf(history).byId.get(id) ?? -1;
}

/** The chat line at `at`. Both indexes hold only positions of chat lines. */
function chatAt(history: readonly Item[], at: number): ChatItem | undefined {
	const item = history[at];
	return item.kind === "chat" ? item : undefined;
}

/** The line the room calls `lineId`, or undefined when this tab does not hold
 * it. */
export function lineByLineId(history: readonly Item[], lineId: number): ChatItem | undefined {
	const at = lineIndexOf(history).byLineId.get(lineId);
	return at === undefined ? undefined : chatAt(history, at);
}

/** The line an archive names by coordinate, or undefined. */
export function lineByCoordinate(history: readonly Item[], coordinate: HistoryCoordinate): ChatItem | undefined {
	const at = lineIndexOf(history).byCoordinate.get(historyCoordinateKey(coordinate));
	return at === undefined ? undefined : chatAt(history, at);
}

/** A chat line with what its text carries stamped on it, so the log reads a
 * field instead of parsing. Stamped where the text is set: on making the
 * line and on any change to its words. */
function stamped(item: ChatItem): ChatItem {
	const carried = lineCarried(item.text);
	if (carried === undefined) {
		if (item.carried === undefined) return item;
		const { carried: _carried, ...plain } = item;
		return plain;
	}
	return { ...item, carried };
}

/** One line with `fields` applied, restamped when the words changed. */
function changed(item: Item, fields: Partial<Item>): Item {
	const next = { ...item, ...fields } as Item;
	return next.kind === "chat" && typeof fields.text === "string" ? stamped(next) : next;
}

export function historyOf(
	projection: PageProjection,
	key: string | null,
	s: Readonly<Pick<State, "histories">> = projection.get(),
): readonly Item[] {
	return key == null ? NO_HISTORY : s.histories.get(key) ?? NO_HISTORY;
}

export function unreadOf(
	projection: PageProjection,
	key: string | null,
	s: Readonly<Pick<State, "unreads">> = projection.get(),
): Unread {
	return key == null ? CAUGHT_UP : s.unreads.get(key) ?? CAUGHT_UP;
}

function writeHistory(
	projection: PageProjection,
	key: string,
	history: readonly Item[],
	unread?: Unread,
): void {
	const state = projection.get();
	const histories = new Map(state.histories);
	if (history.length === 0) histories.delete(key);
	else histories.set(key, history);
	const unreads = unread === undefined ? null : changedUnreads(state.unreads, key, unread);
	projection.set(unreads == null ? { histories } : { histories, unreads });
}

function writeUnread(projection: PageProjection, key: string, unread: Unread): void {
	const unreads = changedUnreads(projection.get().unreads, key, unread);
	if (unreads != null) projection.set({ unreads });
}

/** The unreads map with one conversation's mark replaced, or null when the
 * stored mark already equals it. Subscribers that select the whole map redraw
 * only when it changes, so a line into the conversation being read leaves the
 * map as it is. */
function changedUnreads(current: ReadonlyMap<string, Unread>, key: string, unread: Unread): Map<string, Unread> | null {
	if (sameUnread(current.get(key) ?? CAUGHT_UP, unread)) return null;
	const unreads = new Map(current);
	if (unread.kind === "caught-up") unreads.delete(key);
	else unreads.set(key, unread);
	return unreads;
}

function sameUnread(a: Unread, b: Unread): boolean {
	if (a.kind === "caught-up" || b.kind === "caught-up") return a.kind === b.kind;
	if (a.from !== b.from) return false;
	return a.kind === "unread" && b.kind === "unread" ? a.count === b.count : a.kind === b.kind;
}

/** Keep an unread run attached to a row the reader can still reach. History
 * can lose rows through live scrollback, prefix restoration, or chronological
 * reconciliation. Clearing the whole log clears a mark with nowhere to stand. */
function repairUnreadAfterDrop(unread: Unread, history: readonly Item[], gone: readonly Item[]): Unread {
	if (unread.kind === "caught-up" || !gone.some((item) => item.id === unread.from)) return unread;
	const first = history.find((item) => item.kind !== "chat" || !outOfMain(item.place));
	return first == null ? CAUGHT_UP : { ...unread, from: first.id };
}

// ── Message items ─────────────────────────────────────────────────────────
export function chatItem(
	projection: PageProjection,
	from: string,
	text: string,
	mine: boolean,
	sendState?: SendState,
	attachments?: readonly AttachmentView[],
	at = Date.now(),
	previewUrls?: readonly string[],
): ChatItem {
	return stamped({
		kind: "chat",
		id: projection.allocItemId(),
		from,
		text,
		mine,
		at,
		state: sendState,
		attachments,
		previewUrls,
	});
}

/** Give a file its own UI identity. Message ids locate bubbles. Attachment ids
 * locate independently transferring capabilities inside them. Both come from
 * one tab-local sequence so no data-layer map can confuse the two. */
export function attachmentView(projection: PageProjection, fields: Omit<AttachmentView, "id">): AttachmentView {
	return { id: projection.allocItemId(), ...fields };
}

type AttachmentFields = Omit<Partial<AttachmentView>, "id">;

/** Change any number of files in one conversation with one history scan, one
 * immutable copy, and one store notification. Parallel transfers arrive as a
 * batch because network chunk cadence is not presentation cadence. */
export function updateAttachments(
	projection: PageProjection,
	key: string,
	updates: ReadonlyMap<number, AttachmentFields>,
): void {
	if (updates.size === 0) return;
	if (getConv(projection, key) == null) return;
	const current = historyOf(projection, key);
	let history: Item[] | null = null;
	for (let at = 0; at < current.length; at++) {
		const item = current[at];
		if (item.kind !== "chat" || item.attachments === undefined) continue;
		let changed = false;
		const attachments = item.attachments.map((attachment) => {
			const fields = updates.get(attachment.id);
			if (fields === undefined) return attachment;
			changed = true;
			return { ...attachment, ...fields, id: attachment.id };
		});
		if (!changed) continue;
		if (history === null) history = current.slice();
		history[at] = { ...item, attachments };
	}
	if (history !== null) writeHistory(projection, key, history);
}

/** Change one file. Terminal state changes use this focused form. Progress
 * callbacks use `updateAttachments` through the frame coalescer in the session projection. */
export function updateAttachment(projection: PageProjection, key: string, id: number, fields: AttachmentFields): void {
	updateAttachments(projection, key, new Map([[id, fields]]));
}

export function sysItem(
	projection: PageProjection,
	text: string,
	audience: SysAudience = "here",
	at = Date.now(),
): Extract<Item, { kind: "sys" }> {
	return { kind: "sys", id: projection.allocItemId(), text, at, audience };
}

/** Add one line to a conversation.
 *
 * A conversation nobody is reading counts the line as unread and remembers where
 * the unread run started, which is where the log draws its rule. System lines
 * and notices are not counted, whether they are this tab talking to itself or
 * the room saying something about itself.
 *
 * The history is replaced rather than appended to, because that is what lets a
 * reader tell one version from the next, and the log's own pass over it is
 * memoised on exactly that identity. Past `MAX_SCROLLBACK`, the oldest lines
 * leave through the same release seam a closing conversation uses. */
export function deliver(projection: PageProjection, key: string, item: Item): void {
	const conv = getConv(projection, key);
	if (!conv) return;
	const state = projection.get();
	const read = key === state.activeKey && state.visible;
	// A line the reader will never see must not be counted at them: an unread
	// badge that clears to nothing teaches a reader to stop trusting the badge.
	// Nor is a line this page shows of its own send (one with a send state),
	// which the reader made here and has nothing to catch up on.
	const counts = (item.kind === "chat" || item.kind === "action") &&
		!silencedByIgnore(item, state.ignored) &&
		!(item.kind === "chat" && (item.state != null || outOfMain(item.place)));
	const history = [...historyOf(projection, key, state), item];
	// How much a room says is the room's own choice, and this window's log grew
	// with it for as long as the tab was open.
	const gone = trimHistory(history);
	const admittedUnread = read || !counts
		? unreadOf(projection, key, state)
		: count(unreadOf(projection, key, state), item.id);
	// A run of unread lines that began before the far end still began: the rule
	// hangs on the oldest line there is rather than on one nobody can scroll to.
	const unread = repairUnreadAfterDrop(admittedUnread, history, gone);
	writeHistory(projection, key, history, unread);
	projection.letLinesGo(key, gone);
	const kept = item.kind !== "chat" || item.state == null;
	if (kept) projection.recordLine(conv, item);
}

/** Whether `item` is the only copy of what it says: still on its way, or not
 * sent. It leaves the log by landing or by the reader's own discard. */
function onlyCopy(item: Item): boolean {
	return item.kind === "chat" && (item.unsent != null || item.state === "sending");
}

/** Take the oldest lines past the bound off `history`, and return them. */
function trimHistory(history: Item[]): Item[] {
	const gone: Item[] = [];
	for (let at = 0; history.length > MAX_SCROLLBACK && at < history.length;) {
		if (onlyCopy(history[at])) at += 1;
		else gone.push(...history.splice(at, 1));
	}
	return gone;
}

interface HistoryLine {
	from: string;
	text: string;
	mine: boolean;
	at: number;
	lineId?: number;
	history?: HistoryCoordinate;
	order?: number;
	edited?: boolean;
	attachments?: readonly (Omit<AttachmentView, "id"> | AttachmentView)[];
	previewUrls?: readonly string[];
	links?: readonly LineLink[];
	place?: LinePlace;
	act?: LineAct;
	number?: number;
}

function historyItems(projection: PageProjection, lines: readonly HistoryLine[]): Item[] {
	return lines.map((line) => {
		const attachments = line.attachments?.map((attachment) =>
			"id" in attachment ? attachment : attachmentView(projection, attachment)
		);
		return stamped({
			kind: "chat",
			id: projection.allocItemId(),
			restored: true,
			from: line.from,
			text: line.text,
			mine: line.mine,
			at: line.at,
			...(line.lineId == null ? {} : { lineId: line.lineId }),
			...(line.history == null ? {} : { history: line.history }),
			...(line.order == null ? {} : { order: line.order }),
			...(line.edited == null ? {} : { edited: line.edited }),
			...(attachments == null || attachments.length === 0 ? {} : { attachments }),
			...(line.previewUrls == null || line.previewUrls.length === 0 ? {} : { previewUrls: line.previewUrls }),
			...(line.links == null || line.links.length === 0 ? {} : { links: line.links }),
			...(line.place == null ? {} : { place: line.place }),
			...(line.act == null ? {} : { act: line.act }),
			...(line.number == null ? {} : { number: line.number }),
		});
	});
}

export function historyCoordinateKey(coordinate: HistoryCoordinate): string {
	return `${coordinate.source}\u0000${coordinate.generation}\u0000${coordinate.id}`;
}

function chronologicalOrder(left: Item, right: Item): number {
	if (left.at !== right.at) return left.at - right.at;
	const leftHistory = left.kind === "chat" ? left.history : undefined;
	const rightHistory = right.kind === "chat" ? right.history : undefined;
	const leftOrder = left.kind === "chat" ? left.order ?? 0 : 0;
	const rightOrder = right.kind === "chat" ? right.order ?? 0 : 0;
	if (
		leftHistory && rightHistory && leftHistory.source === rightHistory.source &&
		leftHistory.generation === rightHistory.generation && leftOrder && rightOrder
	) {
		return leftOrder - rightOrder;
	}
	if (!!leftHistory !== !!rightHistory) return leftHistory ? -1 : 1;
	return 0;
}

/** Change any number of drawn lines from an archive account's current truth,
 * without naming them line changes. An archive re-read revising what it
 * already showed is not the reader editing and must not reach the line
 * recorder: recording it would write somebody's account back into an archive
 * it was read from.
 *
 * One history copy and one store notification however many lines moved, the
 * same contract `updateAttachments` keeps, because a re-read revises lines in
 * a batch and the log must not be laid out once per line. */
export function reviseItems(
	projection: PageProjection,
	key: string,
	updates: ReadonlyMap<number, Partial<Item>>,
): void {
	if (updates.size === 0 || getConv(projection, key) == null) return;
	const current = historyOf(projection, key);
	let history: Item[] | null = null;
	for (const [id, fields] of updates) {
		const at = linePosition(current, id);
		if (at < 0) continue;
		history ??= current.slice();
		history[at] = changed(history[at], fields);
	}
	if (history !== null) writeHistory(projection, key, history);
}

/** Insert newly seen lines and reorder the account's existing section by its
 * own chronology. Full recorder coordinates identify the divider independently
 * of its display text. A standing-only account can have an empty section. */
export function insertArchiveLines(
	projection: PageProjection,
	key: string,
	lines: readonly HistoryLine[],
	divider: string,
	section: Pick<HistoryCoordinate, "source" | "generation">,
): void {
	if (getConv(projection, key) == null) return;
	const current = historyOf(projection, key);
	const stood: Item[] = historyItems(projection, lines);
	const matches = (coordinate: Pick<HistoryCoordinate, "source" | "generation"> | undefined) =>
		coordinate?.source === section.source && coordinate.generation === section.generation;
	const dividerAt = current.findIndex((item) => item.kind === "sys" && matches(item.archiveSection));
	const prior = current[dividerAt];
	const dividerItem: Item = prior?.kind === "sys" ? (prior.text === divider ? prior : { ...prior, text: divider }) : {
		kind: "sys",
		id: projection.allocItemId(),
		text: divider,
		at: Date.now(),
		audience: "shared",
		archiveSection: { source: section.source, generation: section.generation },
	};
	let start = dividerAt;
	while (start > 0) {
		const item = current[start - 1];
		if (item.kind !== "chat" || !matches(item.history)) break;
		start -= 1;
	}
	const rows = dividerAt < 0 ? stood : [...current.slice(start, dividerAt), ...stood];
	rows.sort(chronologicalOrder);
	const combined: Item[] = dividerAt < 0
		? [...rows, dividerItem, ...current]
		: [...current.slice(0, start), ...rows, dividerItem, ...current.slice(dividerAt + 1)];
	if (combined.length === current.length && combined.every((item, index) => item === current[index])) return;
	const gone = trimHistory(combined);
	const unread = repairUnreadAfterDrop(unreadOf(projection, key), combined, gone);
	writeHistory(projection, key, combined, unread);
	projection.letLinesGo(key, gone);
}

/** Merge the attached session's own archive into its live log. Unlike a
 * separately shared history prefix, these rows fill gaps on either side of
 * live rows. The conversation's own order resolves equal timestamps. Archive
 * coordinates remain identity-only. */
export function reconcileHistory(
	projection: PageProjection,
	key: string,
	lines: readonly HistoryLine[],
	divider: string,
): void {
	if (getConv(projection, key) == null) return;
	const stood = historyItems(projection, lines).sort(chronologicalOrder);
	const current = historyOf(projection, key);
	const boundaryAt = current.findIndex((item) => item.kind === "sys" && item.historyBoundary === "session");
	let base: readonly Item[] = current;
	if (boundaryAt >= 0) {
		const boundary = current[boundaryAt];
		if (boundary.text !== divider) {
			const updated = current.slice();
			updated[boundaryAt] = { ...boundary, text: divider };
			base = updated;
		}
	} else if (stood.length > 0) {
		stood.push({
			kind: "sys",
			id: projection.allocItemId(),
			text: divider,
			at: stood[stood.length - 1].at,
			audience: "shared",
			historyBoundary: "session",
		});
	}
	const combined = [...base, ...stood].sort(chronologicalOrder);
	if (combined.length === current.length && combined.every((item, index) => item === current[index])) return;
	const gone = trimHistory(combined);
	const unread = repairUnreadAfterDrop(unreadOf(projection, key), combined, gone);
	writeHistory(projection, key, combined, unread);
	projection.letLinesGo(key, gone);
}

/** One more unread line. A run that is already going keeps the line it started
 * on. A rule still up from the last visit adopts that same line, so arriving,
 * reading, and being interrupted again does not move the mark up the log. */
function count(unread: Unread, at: number): Unread {
	if (unread.kind === "unread") return { ...unread, count: unread.count + 1 };
	return { kind: "unread", count: 1, from: unread.kind === "rule-only" ? unread.from : at };
}

/** Deliver into whatever conversation is on screen, and say whether one was.
 *
 * The answer matters to a caller latching "already said": a truth delivered
 * while the join card is up reaches nobody, and latching it anyway guarantees
 * it is never said at all. */
export function deliverActive(projection: PageProjection, item: Item): boolean {
	const key = projection.get().activeKey;
	if (key == null) return false;
	deliver(projection, key, item);
	return true;
}

/** Change one line in place, by id. This is how the data layer moves a message
 * between sending, failed, and confirmed: it holds the id, never a DOM node. */
export function updateItem(projection: PageProjection, key: string, id: number, fields: Partial<Item>): void {
	const conv = getConv(projection, key);
	if (!conv) return;
	const current = historyOf(projection, key);
	const at = linePosition(current, id);
	if (at < 0) return;
	const previous = current[at];
	const history = current.slice();
	const next = changed(previous, fields);
	history[at] = next;
	writeHistory(projection, key, history);
	// Kept history follows a line's life: a withdrawal or an edit on a chat
	// line reaches the recorder, so a kept copy cannot outlive a takedown.
	if (next.kind === "chat") {
		const change = fields as { withdrawn?: boolean; text?: string };
		if (change.withdrawn === true) {
			projection.recordLine(conv, next, "withdrawn");
			detachDraftsFromLines(projection, key, (line) => line === id);
		} else if (typeof change.text === "string") projection.recordLine(conv, next, "edited");
		else if (
			Object.hasOwn(fields, "state") && previous.kind === "chat" && previous.state != null &&
			next.state == null
		) projection.recordLine(conv, next);
	}
}

/** Reconcile the drafts aimed at authority the room has withdrawn, those set
 * aside among them. Empty input was the withdrawal intent and is complete. New words or files belong to the
 * reader, so preserve them while removing the stale edit target. Their next
 * submission becomes a new line instead of retrying an impossible mutation. */
function detachDraftsFromLines(projection: PageProjection, key: string, retired: (id: number) => boolean): boolean {
	const draftsState = projection.get().drafts;
	let drafts: Map<string, Draft> | null = null;
	for (const [slot, draft] of draftsState) {
		if (draftConv(slot) !== key) continue;
		const left = detachedDraft(draft, retired);
		if (left === draft) continue;
		drafts ??= new Map(draftsState);
		if (left == null) drafts.delete(slot);
		else drafts.set(slot, left);
	}
	if (drafts == null) return false;
	projection.set({ drafts });
	return true;
}

/** The reader has caught up with this conversation. The unread count clears at
 * once. The rule in the log stays a moment longer, so arriving at a conversation
 * still shows you where you left off. */
export function markRead(projection: PageProjection, key: string): void {
	const unread = unreadOf(projection, key);
	if (unread.kind !== "unread") return;
	writeUnread(projection, key, { kind: "rule-only", from: unread.from });
}

/** Take down the "New messages" rule, leaving the unread count as it is. Called
 * a moment after the reader arrives, so the rule is seen and then retires. */
export function clearUnreadRule(projection: PageProjection, key: string): void {
	// Only a rule that has outlived its run retires. A conversation still taking
	// lines is not caught up, so a timer landing late cannot strip its mark.
	if (unreadOf(projection, key).kind !== "rule-only") return;
	writeUnread(projection, key, CAUGHT_UP);
}
/** Empty this conversation's history in this window.
 *
 * Yours and only yours: the room keeps what was said and hands it back on the
 * way in again, so this is a window being tidied rather than anything being
 * destroyed. That is the whole reason it needs no permission. There is nothing
 * here to ask anybody about. A line nobody else has yet stays. */
export function clearHistory(projection: PageProjection, key: string): void {
	if (getConv(projection, key) === null) return;
	const history = historyOf(projection, key);
	const left = history.filter(onlyCopy);
	const gone = history.filter((item) => !onlyCopy(item));
	if (gone.length === 0) return;
	writeHistory(projection, key, left.length === 0 ? NO_HISTORY : left, CAUGHT_UP);
	// The third way lines leave the log, through the same door as the other
	// two: the scrollback trim and a closing conversation both hand what their
	// departing lines were holding (object URLs, blob capabilities, the
	// references governing our own lines) to the release seam. Bypassing it
	// here kept all of that alive until the directory session ended, for a
	// reader who had just asked for the room to be emptied.
	projection.letLinesGo(key, gone);
}
/** Find the line a room names, and change it.
 *
 * By the room's own id rather than ours, because that is the only name both
 * sides share. A line nobody has (one that arrived before this tab did, or was
 * already cleared from this window) is not an error: the room said something
 * about a line we do not hold, and the right answer is to do nothing. The
 * change itself goes through `updateItem`, the one seam that keeps history
 * accurate: a room saying a line was edited or withdrawn must reach the archive
 * recorder exactly as a reader's own edit does, or the kept copy outlives the
 * takedown it claims to follow. */
export function applyLineChange(
	projection: PageProjection,
	key: string,
	lineId: number,
	change: { text?: string; edited?: boolean; withdrawn?: boolean },
): void {
	if (getConv(projection, key) === null) return;
	const item = lineByLineId(historyOf(projection, key), lineId);
	if (item === undefined) return;
	updateItem(projection, key, item.id, change);
}

/** Retire the mutation names granted by one room membership without erasing
 * what the reader saw. A recreated room starts its line counter again, so an
 * old id must not survive to name an unrelated line in the next generation. */
export function retireRoomLineIds(projection: PageProjection, key: string): void {
	if (getConv(projection, key)?.type !== "room") return;
	retireLineIds(projection, key);
}

/** Put `merged` where `into` stands and drop `gone`, in one history write. */
export function foldLine(projection: PageProjection, key: string, into: Item, merged: Item, gone: Item): void {
	const combined = historyOf(projection, key).filter((item) => item !== gone).map((item) =>
		item === into ? merged : item
	);
	writeHistory(projection, key, combined, repairUnreadAfterDrop(unreadOf(projection, key), combined, [gone]));
	projection.letLinesGo(key, [into]);
}

/** Drop a line that was never sent and holds the only copy of what it was to
 * send. Says whether line `id` was one. */
export function discardUnsent(projection: PageProjection, key: string, id: number): boolean {
	const gone = historyOf(projection, key).find((item) => item.id === id);
	if (gone?.kind !== "chat" || !holdsUnsent(gone)) return false;
	const left = historyOf(projection, key).filter((item) => item !== gone);
	writeHistory(projection, key, left, repairUnreadAfterDrop(unreadOf(projection, key), left, [gone]));
	projection.letLinesGo(key, [gone]);
	return true;
}

/** Retire live names and edit authority together, preserving text and drafts. */
function retireLineIds(projection: PageProjection, key: string): boolean {
	const current = historyOf(projection, key);
	let history: Item[] | null = null;
	const retiredIds = new Set<number>();
	for (let at = 0; at < current.length; at++) {
		const item = current[at];
		if (item.kind !== "chat" || (item.held !== true && item.lineId == null)) continue;
		history ??= current.slice();
		const { lineId: _lineId, ...retired } = item;
		history[at] = { ...retired, held: false };
		retiredIds.add(item.id);
	}
	if (history !== null) writeHistory(projection, key, history);
	return retiredIds.size > 0 && detachDraftsFromLines(projection, key, (id) => retiredIds.has(id));
}
