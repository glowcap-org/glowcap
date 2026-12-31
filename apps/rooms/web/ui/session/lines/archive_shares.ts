// Incoming choices select session archive custody. Displayed files retain the
// exact reader through offer dismissal and later workspace selection changes.
import { conversationById } from "../conversation_lookup.ts";
import { LOCAL_LIMITS } from "../changes/local_limits.ts";
import { archiveDropFull, archiveReadFull } from "../../../../lib/text/archive.ts";
import { sessionNotices, sharedHistoryLabel } from "../../../../lib/text/session_notices.ts";
import type { RoomsTab } from "../tab.ts";
import type { RoomsSession } from "../session.ts";
import type { SessionRequests } from "../requests.ts";
import type { WorkspaceActs } from "../acts.ts";
import type { AttachedSessionFiles } from "./attached_files.ts";
import type { PresentedFile } from "./files.ts";
import { ArchiveSource } from "./history.ts";
import { conversationIdentity, coordinate, type ReceivedArchive } from "../model.ts";
import * as state from "../../state/all.ts";
import { reconcileSharedArchive } from "./shared_archive.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import { revisionReadKey, type SessionReads } from "../link/reads.ts";
import { outcome } from "../changes/outcome.ts";

function offerIdentity(row: ReceivedArchive): string {
	return JSON.stringify([
		row.id,
		row.channel,
		row.directory,
		row.kind,
		row.conversation,
		row.from,
		row.access,
		row.source,
		row.durable,
	]);
}

type Reading = Pick<
	WorkspaceActs,
	| "readArchiveShare"
	| "dropArchiveShare"
	| "shareArchiveHistory"
	| "offerDurableArchive"
	| "listIssuedArchiveShares"
	| "revokeIssuedArchiveShare"
>;
/** What archive shares read of the session: the workspace, the reads and
 * actions a share runs, and whether the session permits a read. */
export type ArchiveSession =
	& Pick<RoomsSession, "current" | "candidateBeforeSending" | "permits" | "request">
	& {
		readonly reads: Pick<SessionReads, "run">;
		readonly requests: Pick<SessionRequests, "direct" | "replace" | "run">;
	};

export function archiveActs(
	tab: RoomsTab,
	session: ArchiveSession,
	files: AttachedSessionFiles<PresentedFile>,
): Reading {
	const running = new Map<string, Promise<string>>();
	const share = (
		key: string,
		peer: string | undefined,
		records: "line" | "standing",
		durable: boolean,
	): Promise<string> =>
		outcome(async () => {
			const conversation = state.getConv(tab.store, key);
			if (conversation == null || conversation.type === "directory") {
				throw new LocalRefusal("pick-conversation");
			}
			const kind = records === "standing" ? "standing" : conversation.type === "room" ? "room" : "direct";
			const original = conversationById(session.current, conversation.persistId);
			if (original == null) throw new LocalRefusal("conversation-gone");
			const identity = conversationIdentity(original);
			const recipient = conversation.type === "dm"
				? conversation.persistId
				: await session.requests.direct(conversation.dir, peer?.trim() || "");
			// The introduction went through. The share needs its row, which an
			// unread session does not name.
			if (recipient == null) throw new LocalRefusal("archive-unsent");
			const selected = conversationById(session.current, conversation.persistId);
			if (selected == null || conversationIdentity(selected) !== identity) {
				throw new LocalRefusal("conversation-changed");
			}
			await session.requests.run(durable ? "offerDurableArchive" : "shareArchiveHistory", [
				conversation.persistId,
				recipient,
				kind,
				crypto.randomUUID(),
				sharedHistoryLabel(conversation.id),
			]);
		});
	// Each drop rewrites the whole list, so one starts from what the last left.
	let dropping: Promise<unknown> = Promise.resolve();
	function drop(id: string, identity: string): Promise<void> {
		const next = dropping.then(() => dropOne(id, identity));
		// tolerant: the caller holds `next` and shows its failure.
		dropping = next.catch(() => {});
		return next;
	}
	async function dropOne(id: string, identity: string): Promise<void> {
		const snapshot = await session.candidateBeforeSending();
		const shares = snapshot.intent.archiveShares;
		if (shares == null) return;
		const selected = shares.find((row) => row.id === id);
		if (selected == null) return;
		if (offerIdentity(selected) !== identity) {
			throw new LocalRefusal("history-offer-changed");
		}
		snapshot.intent.archiveShares = shares.filter((row) => row.id !== id);
		await session.requests.replace(snapshot);
	}
	async function read(id: string): Promise<string> {
		const selected = session.current?.intent.archiveShares?.find((row) => row.id === id);
		if (selected == null) return sessionNotices.archiveOfferMissing;
		const identity = offerIdentity(selected);
		const receiving = state.convByPersistId(tab.store, selected.channel);
		if (receiving == null) return sessionNotices.receivingConversationMissing;
		const receivingIntent = conversationById(session.current, selected.channel);
		if (receivingIntent == null) return sessionNotices.receivingConversationMissing;
		const receivingIdentity = conversationIdentity(receivingIntent);
		const fresh = () => {
			const current = session.current?.intent.archiveShares?.find((row) => row.id === id);
			const conversation = state.convByPersistId(tab.store, selected.channel);
			const intent = conversationById(session.current, selected.channel);
			return current != null && offerIdentity(current) === identity && session.permits("readArchive") &&
				conversation?.key === receiving.key && intent != null &&
				receivingIdentity === conversationIdentity(intent);
		};
		state.patchArchiveShare(tab.store, id, { status: "reading", error: "" });
		let source: ArchiveSource | null = null;
		try {
			source = new ArchiveSource(
				await session.request((workspace) =>
					workspace.archiveReader(coordinate("archiveAccess", selected.access), session.permits("readFile"))
				),
			);
			if (!fresh()) throw new LocalRefusal("history-offer-changed");
			const records = await source.readAll(
				JSON.stringify({
					source: null,
					generation: null,
					kind: selected.kind === "standing" ? "standing" : "line",
					conversationKind: selected.kind === "standing" ? null : selected.kind,
					directory: selected.directory,
					conversation: selected.conversation,
					digest: null,
				}),
				fresh,
				"history-invalid",
			);
			if (!fresh()) throw new LocalRefusal("history-offer-changed");
			const selectedSource = source;
			reconcileSharedArchive(
				tab,
				receiving.key,
				records,
				selected.from,
				{ files, source: (record, index) => selectedSource.file(record, index) },
			);
			await drop(id, identity);
			return "";
		} catch (error) {
			const reason = refusalText(error);
			if (fresh()) state.patchArchiveShare(tab.store, id, { status: "unavailable", error: reason });
			return reason;
		} finally {
			source?.release();
		}
	}
	return {
		shareArchiveHistory: (key, peer, records = "line") => share(key, peer, records, false),
		offerDurableArchive: (key, peer, records = "line") => share(key, peer, records, true),
		listIssuedArchiveShares: () =>
			session.reads.run(
				revisionReadKey("issuedShares", session.current?.intent.archive, session.current?.revision),
				() => session.request((workspace) => workspace.issuedArchiveShares()),
			),
		revokeIssuedArchiveShare: (id) => outcome(() => session.requests.run("revokeIssuedArchiveShare", [id])),
		readArchiveShare: (id) => {
			const existing = running.get(id);
			if (existing != null) return existing;
			if (running.size >= LOCAL_LIMITS.reads) {
				return Promise.resolve(archiveReadFull);
			}
			const task = read(id).finally(() => running.delete(id));
			running.set(id, task);
			return task;
		},
		dropArchiveShare: (id) => {
			if (running.has(id)) return;
			if (running.size >= LOCAL_LIMITS.reads) {
				state.patchArchiveShare(tab.store, id, {
					status: "unavailable",
					error: archiveDropFull,
				});
				return;
			}
			const selected = session.current?.intent.archiveShares?.find((row) => row.id === id);
			if (selected == null) return;
			const identity = offerIdentity(selected);
			state.patchArchiveShare(tab.store, id, { status: "dropping", error: "" });
			const task = drop(id, identity).then(() => "", (error: unknown) => {
				const why = refusalText(error);
				const current = session.current?.intent.archiveShares?.find((row) => row.id === id);
				if (current != null && offerIdentity(current) === identity) {
					state.patchArchiveShare(tab.store, id, { status: "unavailable", error: why });
				}
				return why;
			}).finally(() => running.delete(id));
			running.set(id, task);
		},
	};
}
