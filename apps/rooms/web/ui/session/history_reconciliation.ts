// Reconcile one attached session archive read with the live log already drawn.
// Archive coordinates name the same message across both paths. A missing row
// is inserted by time. An existing row receives the archive's current edit,
// withdrawal, and file shape without replacing unchanged file custody.

import * as store from "../store.ts";
import type { ArchiveLine, ArchiveRecord } from "../../../lib/archive/record.ts";
import {
	adoptableArchiveDigests,
	archivedAttachmentsMatch,
	archivedAttachmentViews,
	archivedLine,
	archivedWithdrawal,
	archivedWords,
	archivedWordsMatch,
} from "../archive_content.ts";
import { fetchesOnArrival } from "../media.ts";
import { type Item, silencedFrom } from "../conversation.ts";
import type { RoomsPageContext } from "../page.ts";
import type { ArchivedFiles } from "./attached_files.ts";
import {
	keeperDevice,
	keeperPeer,
	keeperPeerAndDevice,
	keeperPeerAndSession,
	keeperSession,
} from "../../../lib/text/attached.ts";

/** Apply the archive's current rows and report whether any remain visible. */
export function reconcileAttachedHistory(
	page: RoomsPageContext,
	key: string,
	records: readonly ArchiveRecord[],
	held: ArchivedFiles | null,
	custody?: { readonly local: boolean; readonly peer: boolean },
): boolean {
	const history = store.historyOf(page.projection, key);
	const materialize = (record: ArchiveLine) => ({
		...archivedLine(record),
		mine: record.mine,
		attachments: held == null
			? archivedAttachmentViews(record.attachments).map((attachment) =>
				store.attachmentView(page.projection, attachment)
			)
			: record.attachments.map((_attachment, index) => held.files.holdArchived(record, index, held.source)),
	});
	const openLine = (line: ReturnType<typeof materialize>) => {
		if (held == null) return;
		for (const attachment of line.attachments) {
			if (
				attachment.lost !== true &&
				fetchesOnArrival(attachment, silencedFrom(line.from, line.mine, page.projection.get().ignored))
			) held.files.open(key, attachment.id);
		}
	};
	const lines: ReturnType<typeof materialize>[] = [];
	const revisions = new Map<number, Partial<Item>>();
	let retained = false;
	for (const record of records) {
		if (record.kind !== "line") continue;
		const current = store.lineByCoordinate(history, record);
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
		if (adoptedDigests != null) {
			for (const [index, attachment] of (current.attachments ?? []).entries()) {
				if (adoptedDigests.has(attachment.id)) {
					held?.files.adoptArchived(key, attachment.id, record, index, held.source);
				}
			}
			store.updateAttachments(page.projection, key, adoptedDigests);
		}
		const attachmentsChanged = !exactAttachments && adoptedDigests == null;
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
		if (line !== null) openLine(line);
	}
	store.reviseItems(page.projection, key, revisions);
	const device = page.controllerSelection.getSnapshot().kind !== "attached";
	const local = custody?.local ?? true;
	const peer = custody?.peer ?? false;
	const keeper = peer && local
		? device ? keeperPeerAndDevice : keeperPeerAndSession
		: peer
		? keeperPeer
		: device
		? keeperDevice
		: keeperSession;
	store.reconcileHistory(page.projection, key, lines, keeper);
	for (const line of lines) openLine(line);
	return retained;
}

type HistoryRead =
	| { phase: "loading" }
	| { phase: "ready"; records: ArchiveRecord[]; local: boolean; peer: boolean; held: ArchivedFiles | null }
	| { phase: "unavailable"; error: string };

/** Render Rust-owned history read progress. Scheduling and freshness stay there. */
export function projectAttachedHistoryRead(
	page: RoomsPageContext,
	key: string,
	result: HistoryRead,
): void {
	const room = store.getConv(page.projection, key);
	if (result.phase === "loading") {
		if (room?.type === "room" && room.earlierHistory === "unasked") {
			store.setEarlierHistory(page.projection, key, "loading");
		}
	} else if (result.phase === "ready") {
		const retained = reconcileAttachedHistory(page, key, result.records, result.held, {
			local: result.local,
			peer: result.peer,
		});
		if (room?.type === "room") {
			store.setEarlierHistory(page.projection, key, retained ? "shown" : "empty");
		}
	} else {
		if (room?.type === "room") store.setEarlierHistory(page.projection, key, "unavailable");
		store.noteTrouble(page.projection, "shared session archive", result.error);
	}
}
