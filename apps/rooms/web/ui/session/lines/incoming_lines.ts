import { applyTyping } from "./peer_typing.ts";
import type { DirId } from "../../rust/directory_id.ts";
import { invariant } from "../../../../lib/invariant.ts";
import type { ArchiveCoordinates, LineLink } from "../../../../lib/archive/record.ts";
import { PresenceNarration } from "./presence_narration.ts";
import type { Presence } from "../../../../lib/room/presence.ts";
import type { RoomFacts } from "../../../../lib/room/message.ts";
import { type LineAct, type LinePlace, outOfMain } from "../../../../lib/room/thread_line.ts";
import type { FileDescription } from "./attached_files.ts";
export interface PresentedLine<F extends FileDescription = FileDescription> {
	conversationId: string;
	operation?: string;
	from: string;
	text: string;
	at: number;
	/** Read after it happened. The page learns it and announces nothing. */
	replayed: boolean;
	lineId: number | null;
	change: "said" | "edited" | "refiled" | "withdrawn" | null;
	editable: boolean;
	history: ArchiveCoordinates | null;
	system: boolean;
	presence?: Presence;
	wasOffline?: boolean;
	presenceMoment?: true;
	facts?: RoomFacts;
	previewUrls: string[];
	/** What the session said the line links. The page keeps it as told. */
	links: readonly LineLink[];
	/** Where the room said the line, when it said a thread. */
	place?: LinePlace;
	/** The act the line performs in its thread. */
	act?: LineAct;
	/** A direct line's number in its author's workspace. */
	number?: number;
	attachments: F[];
}
// Writes the session's live lines into the store.

import * as state from "../../state/all.ts";
import { keptLinks } from "../../state/chat/conversation.ts";
import { sameArchiveCoordinates } from "../../../../lib/archive/coordinates.ts";
import { lineNotShowable } from "../../content/text.ts";
import { maybeNotify } from "../../content/notify.ts";
import { applicationModule } from "../../rust/application.ts";
import type { PresenceDescription } from "../../../../lib/text/admission.ts";
import { fetchesOnArrival } from "../../state/chat/media.ts";
import {
	type AttachmentView,
	type ChatItem,
	type Conv,
	type Item,
	silencedFrom,
	type SysAudience,
} from "../../state/chat/conversation.ts";
import type { AttachedSessionFiles } from "./attached_files.ts";
import { earlierConnectionBytesUnavailable } from "../../../../lib/text/attached.ts";
import type { RoomsTab } from "../tab.ts";

/** What one accepted line event calls for, classified once. The kind carries
 * its custody: `refiled`, `replaced`, and `arrived` adopt the event's
 * occurrences into the log. Every other kind releases them, and `withdrawn`
 * and `refiled` also release the occurrences the row they name held. A new
 * kind is added here together with its case in the disposal switch, so its
 * custody decision is written beside the others and nowhere else. */
type Disposition =
	| { readonly kind: "edited"; readonly named: ChatItem | undefined }
	| { readonly kind: "withdrawn"; readonly named: ChatItem | undefined }
	| { readonly kind: "refiled"; readonly named: ChatItem | undefined }
	| { readonly kind: "system"; readonly audience: SysAudience }
	| { readonly kind: "merged"; readonly named: ChatItem; readonly correlated: Item | undefined }
	| { readonly kind: "replaced"; readonly named: ChatItem; readonly correlated: Item | undefined }
	| { readonly kind: "arrived" };

/** What a drawn line takes from the event that names it. Its files are the
 * caller's to keep or replace. */
function confirmedBy(event: PresentedLine, named: ChatItem, correlated: Item | undefined): Partial<ChatItem> {
	const settled = settledByCopy(named);
	return {
		text: event.text,
		...(named.state == null && named.lineId == null && correlated == null ? { at: event.at } : {}),
		state: settled ? undefined : named.state,
		unsent: settled ? undefined : named.unsent,
		correlation: event.lineId != null || event.history != null ? undefined : named.correlation,
		...(event.history == null ? {} : { history: event.history }),
		...(event.lineId == null ? {} : { order: event.lineId, lineId: event.lineId }),
		...(event.editable ? { held: true } : {}),
		previewUrls: event.previewUrls,
		links: keptLinks(event.links),
		...(event.number == null ? {} : { number: event.number }),
	};
}

/** Whether a line says anything: it has text or carries a file. A line posted
 * with links alone has not, until a said event gives it words. */
function hasWords(text: string, attachments: readonly unknown[]): boolean {
	return text !== "" || attachments.length !== 0;
}

/** Whether a room line is state and nothing to read: a line with no words,
 * files, or change of its own. Whatever it carries still folds in, such as a
 * bridge's seat, an introduction, a forgotten offline name, or what the room
 * carries, and the member list and the conversation draw it. Only the log is
 * spared a blank system line. A line that names a line already posted (a
 * withdrawal is empty too) is a line. */
function isStateOnlyRoomEvent(
	text: string,
	attachments: readonly unknown[],
	change: string | null | undefined,
): boolean {
	return !hasWords(text, attachments) && change == null;
}

/** Own the synchronous handoff from one accepted session event to either the
 * visible log or file-capability release. Snapshot topology remains in the
 * state writer. This owner only resolves its stable conversation key. */
export class IncomingLines<F extends FileDescription = FileDescription> {
	readonly #conversationKey: (conversationId: string) => string | null;
	readonly #files: AttachedSessionFiles<F> | null;
	readonly #tab: RoomsTab;
	#presence: PresenceNarration | undefined;

	constructor(
		conversationKey: (conversationId: string) => string | null,
		files: AttachedSessionFiles<F> | null,
		tab: RoomsTab,
	) {
		this.#conversationKey = conversationKey;
		this.#files = files;
		this.#tab = tab;
	}

	apply(event: PresentedLine<F>): void {
		const key = this.#conversationKey(event.conversationId);
		if (key == null) {
			this.#releaseIncoming(event);
			return;
		}
		const conversation = state.getConv(this.#tab.store, key);
		if (conversation == null) {
			this.#releaseIncoming(event);
			return;
		}
		const mine = event.from === state.dirNick(this.#tab.store, conversation.dir);
		// What the room states about itself folds in whatever else the line
		// carries, before any line is judged to be state alone and spared the
		// log: a statement with no words is exactly the line that is.
		if (event.facts?.subject != null) state.setSubject(this.#tab.store, key, event.facts.subject);
		if (event.facts?.lineBytes != null) state.setLineBytes(this.#tab.store, key, event.facts.lineBytes);
		if (event.facts?.watching != null) state.setWatching(this.#tab.store, key, event.facts.watching);
		if (event.facts?.bridge != null) state.setBridgeFacts(this.#tab.store, key, event.facts.bridge);
		if (event.facts?.carries != null) {
			// A room states what it carries on the new inbox before sending
			// presence. Activity can reach that inbox before seat adoption.
			this.endPresenceMoment(key);
			state.setCarries(this.#tab.store, key, event.facts.carries);
		}
		if (event.presence?.kind === "typing") {
			applyTyping(this.#tab, key, event.presence.name, event.presence.on);
			this.#releaseIncoming(event);
			return;
		}
		// A member who left or went offline is not typing, and a connection
		// that is gone sends no stop.
		if (!event.replayed) {
			const gone = event.presence?.kind === "leave"
				? [event.presence.name]
				: event.presence?.kind === "offline"
				? event.presence.names
				: [];
			for (const name of gone) applyTyping(this.#tab, key, name, false);
		}
		if (isStateOnlyRoomEvent(event.text, event.attachments, event.change)) {
			this.#releaseIncoming(event);
			return;
		}
		// A line said just now is how its author stops typing, whether or not
		// the line can be shown. No separate stop follows it. A replayed line
		// says nothing about now.
		if (event.change === "said" || (!event.system && event.change == null)) {
			// A line visible in the main log separates its presence notices,
			// even when it updates an earlier optimistic bubble.
			if (!outOfMain(event.place)) this.endPresenceMoment(key);
			if (event.change === "said" && !event.replayed) applyTyping(this.#tab, key, event.from, false);
		}
		const unshowable = lineNotShowable(event.from, event.text);
		if (unshowable != null) {
			this.endPresenceMoment(key);
			state.deliver(this.#tab.store, key, state.sysItem(this.#tab.store, unshowable));
			this.#releaseIncoming(event);
			return;
		}
		this.#dispose(event, key, conversation, mine);
	}

	endPresenceMoment(key: string): void {
		this.#presence?.forget(key);
	}

	activityGap(): void {
		this.#presence?.clear();
	}

	/** Settle one accepted line: classify its disposition once, then dispose
	 * of it in the one switch that owns custody. Every case says here what the
	 * event's occurrences become (held into the row it names, or released)
	 * so a disposition cannot enter the log without its custody decision
	 * beside it. The guard order above this point is the classification
	 * order: a typing or state-only line is decided before any change is
	 * read. */
	#dispose(event: PresentedLine<F>, key: string, conversation: Conv, mine: boolean): void {
		const store = this.#tab.store;
		const history = state.historyOf(store, key);
		const recorded = event.history == null
			? undefined
			: history.find((item) => item.kind === "chat" && sameArchiveCoordinates(item.history, event.history));
		const correlated = event.operation == null
			? undefined
			: history.find((item) =>
				item.kind === "chat" && (item.operation === event.operation || item.correlation === event.operation)
			);
		const found = correlated ?? recorded ??
			(event.lineId == null
				? undefined
				: history.find((item) =>
					item.kind === "chat" && item.lineId === event.lineId &&
					(event.history == null || item.history == null)
				));
		const named = found?.kind === "chat" ? found : undefined;
		const disposition: Disposition = event.change === "edited" && event.lineId != null
			? { kind: "edited", named }
			: event.change === "withdrawn" && event.lineId != null
			? { kind: "withdrawn", named }
			: event.change === "refiled" && event.lineId != null
			? { kind: "refiled", named }
			: event.system
			? { kind: "system", audience: event.presence?.kind === "roster" ? "here" : "shared" }
			: named != null &&
					(named.attachments ?? []).every((view) => this.#files?.retains(view.id)) &&
					sameAttachments(named.attachments ?? [], event.attachments)
			? { kind: "merged", named, correlated }
			: named != null
			? { kind: "replaced", named, correlated }
			: { kind: "arrived" };
		switch (disposition.kind) {
			case "edited": {
				if (disposition.named != null) {
					state.updateItem(store, key, disposition.named.id, {
						text: event.text,
						edited: true,
						previewUrls: event.previewUrls.length === 0 ? undefined : event.previewUrls,
						links: keptLinks(event.links),
					});
				}
				this.#releaseIncoming(event);
				return;
			}
			case "withdrawn": {
				// The event is the room's authoritative outcome. Updating the item
				// also retires a matching composer intent while preserving any
				// newer input.
				if (disposition.named != null) {
					this.#files?.release(disposition.named.attachments ?? []);
					state.updateItem(store, key, disposition.named.id, {
						withdrawn: true,
						withdrawal: undefined,
						withdrawalFailure: undefined,
						pendingEdit: undefined,
						editFailure: undefined,
						previewUrls: undefined,
						links: undefined,
					});
				}
				this.#releaseIncoming(event);
				return;
			}
			case "refiled": {
				if (disposition.named == null) {
					this.#releaseIncoming(event);
					return;
				}
				this.#files?.release(disposition.named.attachments ?? []);
				const attachments = this.#holdIncoming(event, conversation.dir);
				state.updateItem(store, key, disposition.named.id, {
					text: event.text,
					previewUrls: event.previewUrls.length === 0 ? undefined : event.previewUrls,
					links: keptLinks(event.links),
					attachments: attachments.length === 0 ? undefined : attachments,
				});
				this.#openArrivingImages(key, event, mine, attachments);
				return;
			}
			case "system": {
				if (event.presenceMoment === true) {
					const narration = this.#presence ??= new PresenceNarration(
						applicationModule().workspaceConversationLimit(),
					);
					const presence = (notice: PresenceDescription) => ({
						details: notice.details,
						replayed: event.replayed,
					});
					narration.present(
						key,
						event.presence,
						event.text,
						event.at,
						(notice) => {
							const item = state.sysItem(store, notice.text, disposition.audience, event.at);
							state.deliver(store, key, { ...item, presence: presence(notice) });
							return item.id;
						},
						(id, notice) => {
							if (!history.some((item) => item.id === id)) return false;
							state.updateItem(store, key, id, { text: notice.text, presence: presence(notice) });
							return true;
						},
						event.replayed,
						event.wasOffline,
					);
				} else {
					this.endPresenceMoment(key);
					const item = state.sysItem(store, event.text, disposition.audience, event.at);
					const presence = event.replayed && event.presence != null ? { replayed: true } : undefined;
					state.deliver(store, key, { ...item, presence });
				}
				this.#releaseIncoming(event);
				return;
			}
			case "merged": {
				// Replayed authority carries fresh capability occurrences for the
				// same immutable bytes. Keep settled object URLs and transfer
				// state; only the duplicate occurrences need releasing. An
				// optimistic send also owns its presentation identity:
				// confirmation settles authority and send state, but must not
				// regroup or remount the bubble by replacing its local time.
				const { named, correlated } = disposition;
				const first = this.#givesFirstWords(event, named);
				state.updateItem(store, key, named.id, confirmedBy(event, named, correlated));
				if (first) this.#notifyArrival(conversation, mine, event);
				this.#releaseIncoming(event);
				return;
			}
			case "replaced": {
				const { named, correlated } = disposition;
				const attachments = this.#holdIncoming(event, conversation.dir);
				const first = this.#givesFirstWords(event, named);
				if (attachments.length > 0) this.#files?.release(named.attachments ?? []);
				state.updateItem(store, key, named.id, {
					...confirmedBy(event, named, correlated),
					...(attachments.length === 0 ? {} : { attachments }),
				});
				this.#openArrivingImages(key, event, mine, attachments);
				if (first) this.#notifyArrival(conversation, mine, event);
				return;
			}
			case "arrived": {
				const attachments = this.#holdIncoming(event, conversation.dir);
				const item = state.chatItem(
					store,
					event.from,
					event.text,
					mine,
					undefined,
					undefined,
					event.at,
				);
				state.deliver(store, key, {
					...item,
					...(event.history == null ? {} : { history: event.history }),
					...(event.history == null || event.lineId == null ? {} : { order: event.lineId }),
					...(attachments.length === 0 ? {} : { attachments }),
					...(event.lineId == null ? {} : { lineId: event.lineId }),
					...(event.editable ? { held: true } : {}),
					...(event.previewUrls.length === 0 ? {} : { previewUrls: event.previewUrls }),
					...(event.links.length === 0 ? {} : { links: event.links }),
					...(event.place == null ? {} : { place: event.place }),
					...(event.act == null ? {} : { act: event.act }),
					...(event.number == null ? {} : { number: event.number }),
				});
				this.#openArrivingImages(key, event, mine, attachments);
				if (hasWords(event.text, event.attachments)) this.#notifyArrival(conversation, mine, event);
				return;
			}
			default: {
				// Unreachable while the union above is handled: a new kind fails
				// this typecheck before it can run. A kind's case must say its
				// custody when it is written.
				const unhandled: never = disposition;
				invariant(false, `unhandled line disposition: ${String(unhandled)}`);
			}
		}
	}

	/** Whether `event` is the said event that gives a shown line, posted with
	 * links alone, its first words. It reaches a reader as an arrival does. */
	#givesFirstWords(event: PresentedLine<F>, named: ChatItem): boolean {
		return event.change === "said" && hasWords(event.text, event.attachments) &&
			!hasWords(named.text, named.attachments ?? []);
	}

	/** Tell the person a direct line arrived, when the page is not showing it. */
	#notifyArrival(conversation: Conv, mine: boolean, event: PresentedLine<F>): void {
		const store = this.#tab.store;
		const key = conversation.key;
		// A thread's line is not a message to the person, so it announces nothing.
		if (outOfMain(event.place)) return;
		if (
			conversation.type === "dm" && !mine && !event.replayed && store.get().activeKey !== key &&
			!silencedFrom(event.from, false, store.get().ignored)
		) maybeNotify(store, event.from, event.text || event.attachments[0]?.name || "sent a file");
	}

	#holdIncoming(event: PresentedLine<F>, directory: DirId): AttachmentView[] {
		if (event.attachments.length === 0) return [];
		const files = this.#files;
		invariant(files != null, "the incoming lines have no file capability owner");
		const unavailable = this.#tab.store.get().dirs.get(directory)?.session === "disconnected"
			? earlierConnectionBytesUnavailable
			: undefined;
		return event.attachments.map((attachment) => files.hold(attachment, unavailable));
	}

	#releaseIncoming(event: PresentedLine<F>): void {
		if (event.attachments.length === 0) return;
		invariant(this.#files != null, "the incoming lines have no file capability owner");
		this.#files.releaseIncoming(event.attachments);
	}

	#openArrivingImages(
		key: string,
		event: PresentedLine<F>,
		mine: boolean,
		views: readonly AttachmentView[],
	): void {
		const silenced = silencedFrom(event.from, mine, this.#tab.store.get().ignored);
		for (const [index, view] of views.entries()) {
			const attachment = event.attachments[index];
			if (attachment != null && fetchesOnArrival(attachment, silenced)) this.#files?.open(key, view.id);
		}
	}
}

/** Whether the room's copy of `named` settles how the line shows. A send
 * still waiting for its receipt shows as it does until the receipt comes. A
 * line shown as not confirmed has its proof in the copy. */
function settledByCopy(named: { awaitingReceipt?: boolean; state?: string }): boolean {
	return !named.awaitingReceipt || named.state === "unconfirmed";
}

function sameAttachments<F extends FileDescription>(
	views: readonly AttachmentView[],
	incoming: PresentedLine<F>["attachments"],
): boolean {
	return views.length === incoming.length && views.every((view, index) => {
		const attachment = incoming[index];
		return attachment != null && view.name === attachment.name && view.mime === attachment.mime &&
			view.size === attachment.size && (view.width ?? 0) === attachment.width &&
			(view.height ?? 0) === attachment.height;
	});
}
