// Reconcile one attached session archive read with the live log already drawn.
// Archive coordinates name the same message across both paths. A missing row
// is inserted by time. An existing row receives the archive's current edit,
// withdrawal, and file shape without replacing unchanged file custody.

import * as state from "../../state/all.ts";
import type { ArchiveLine, ArchiveRecord } from "../../../../lib/archive/record.ts";
import {
	adoptableArchiveDigests,
	archivedAttachmentsMatch,
	archivedLine,
	archivedWithdrawal,
	archivedWords,
	archivedWordsMatch,
} from "../../content/archive_content.ts";
import type { Item } from "../../state/chat/conversation.ts";
import type { RoomsTabParts } from "../tab.ts";
import { type ArchivedFiles, archivedFiles, openArchivedPictures } from "./attached_files.ts";
import {
	keeperDevice,
	keeperPeer,
	keeperPeerAndDevice,
	keeperPeerAndSession,
	keeperSession,
} from "../../../../lib/text/attached.ts";

/** Apply the archive's current rows and report whether any remain visible. */
export function reconcileAttachedHistory(
	tab: RoomsTabParts,
	key: string,
	records: readonly ArchiveRecord[],
	held: ArchivedFiles | null,
	custody?: { readonly local: boolean; readonly peer: boolean },
): boolean {
	const history = state.historyOf(tab.store, key);
	const materialize = (record: ArchiveLine) => ({
		...archivedLine(record),
		mine: record.mine,
		attachments: archivedFiles(tab, record, held),
	});
	const lines: ReturnType<typeof materialize>[] = [];
	const revisions = new Map<number, Partial<Item>>();
	let retained = false;
	for (const record of records) {
		if (record.kind !== "line") continue;
		const current = state.lineByCoordinate(history, record);
		if (record.state === "withdrawn") {
			if (current != null && current.withdrawn !== true) {
				held?.files.release(current.attachments ?? []);
				revisions.set(current.id, archivedWithdrawal(record));
			} else if (current != null && current.at !== record.at) {
				revisions.set(current.id, { at: record.at });
			}
			continue;
		}
		retained = true;
		if (current == null) {
			lines.push(materialize(record));
			continue;
		}
		const exactAttachments = archivedAttachmentsMatch(current, record);
		const adoptedDigests = exactAttachments ? null : adoptableArchiveDigests(current, record);
		const attachmentsChanged = !exactAttachments && adoptedDigests == null;
		if (!attachmentsChanged) {
			for (const [index, attachment] of (current.attachments ?? []).entries()) {
				held?.files.adoptArchived(key, attachment.id, record, index, held.source);
			}
		}
		if (adoptedDigests != null) state.updateAttachments(tab.store, key, adoptedDigests);
		if (
			!attachmentsChanged && current.mine === record.mine && archivedWordsMatch(current, record)
		) continue;
		const line = attachmentsChanged ? materialize(record) : null;
		if (attachmentsChanged) held?.files.release(current.attachments ?? []);
		revisions.set(current.id, {
			...archivedWords(record),
			mine: record.mine,
			...(line == null ? {} : { attachments: line.attachments.length === 0 ? undefined : line.attachments }),
		});
		if (line !== null) openArchivedPictures(tab, key, line, held);
	}
	state.reviseItems(tab.store, key, revisions);
	const device = tab.open.getSnapshot().kind !== "attached";
	const local = custody?.local ?? true;
	const peer = custody?.peer ?? false;
	const keeper = peer && local
		? device ? keeperPeerAndDevice : keeperPeerAndSession
		: peer
		? keeperPeer
		: device
		? keeperDevice
		: keeperSession;
	state.reconcileHistory(tab.store, key, lines, keeper);
	for (const line of lines) openArchivedPictures(tab, key, line, held);
	return retained;
}

type HistoryRead =
	| { phase: "loading" }
	| { phase: "ready"; records: ArchiveRecord[]; local: boolean; peer: boolean; held: ArchivedFiles | null }
	| { phase: "unavailable"; error: string };

/** Render Rust-owned history read progress. Scheduling and freshness stay there. */
export function projectAttachedHistoryRead(
	tab: RoomsTabParts,
	key: string,
	result: HistoryRead,
): void {
	const room = state.getConv(tab.store, key);
	if (result.phase === "loading") {
		if (room?.type === "room" && room.earlierHistory === "unasked") {
			state.setEarlierHistory(tab.store, key, "loading");
		}
	} else if (result.phase === "ready") {
		const retained = reconcileAttachedHistory(tab, key, result.records, result.held, {
			local: result.local,
			peer: result.peer,
		});
		if (room?.type === "room") {
			state.setEarlierHistory(tab.store, key, retained ? "shown" : "empty");
		}
	} else {
		if (room?.type === "room") state.setEarlierHistory(tab.store, key, "unavailable");
		state.noteTrouble(tab.store, "shared session archive", result.error);
	}
}
