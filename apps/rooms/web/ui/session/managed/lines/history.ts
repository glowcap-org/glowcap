// One reader owns the selected archive. File sources retain that exact reader.
// Changing selection never retargets an already displayed record.
import { LocalRefusal, refusalText } from "../../../../../lib/text/failure.ts";
import { conversationById } from "../conversation_lookup.ts";
import { managedSessionText as managedText } from "../../../../../lib/text/managed_session.ts";
import type { RoomsManagedArchive } from "../../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { directHistoryId } from "../../../application.ts";
import type { RoomsPageContext } from "../../../page.ts";
import type { ManagedRoomsSession } from "../session.ts";
import type { AttachedSessionFiles, HeldFile } from "../../attached_files.ts";
import type { PresentedFile } from "./files.ts";
import type { ArchiveLine, ArchiveRecord } from "../../../../../lib/archive/record.ts";
import { archiveRecordDocument, parseArchiveRecordDocument } from "../../../../../lib/archive/record_document.ts";
import { MAX_ARCHIVE_READ, MAX_ARCHIVE_RECORDS } from "../../../../../lib/application_data.ts";
import { conversationIdentity, type WorkspaceSnapshot } from "../model.ts";
import { projectAttachedHistoryRead } from "../../history_reconciliation.ts";
import { convByPersistId, setArchiveTarget, toast } from "../../../store.ts";
import type { ArchiveTargetView } from "../../../content/archive_model.ts";

/** One held archive reader. A record crosses from the session as the runtime's
 * document: it is parsed here on its way in and written back as that document
 * when its bytes are asked for, so nothing past this class holds one unparsed. */
export class ArchiveSource {
	readonly #reader: RoomsManagedArchive;
	/** Whether the link this was opened over has been replaced. A file held
	 * through it then takes its next reader from the next read of its line. */
	readonly #ended: (() => boolean) | undefined;
	#references = 1;
	constructor(reader: RoomsManagedArchive, ended?: () => boolean) {
		this.#reader = reader;
		this.#ended = ended;
	}
	release(): void {
		if (--this.#references === 0) this.#reader.free();
	}
	/** Read every record `filter` selects, page by page, stopping early once
	 * `fresh` says the reader has moved on. The caller asks `fresh` again where
	 * it uses the records. An archive that breaks its own paging is refused as
	 * `invalid`. */
	async readAll(
		filter: string,
		fresh: () => boolean,
		invalid: "archive-invalid" | "history-invalid",
	): Promise<ArchiveRecord[]> {
		const records: ArchiveRecord[] = [];
		for (let after = "0";;) {
			const page = await this.#read(filter, after);
			if (!fresh()) return records;
			records.push(...page.records);
			if (records.length > MAX_ARCHIVE_RECORDS || (page.more && records.length === MAX_ARCHIVE_RECORDS)) {
				throw new LocalRefusal(invalid, { cause: "the archive exceeded its declared record bound" });
			}
			if (!page.more) return records;
			if (page.records.length === 0) {
				throw new LocalRefusal(invalid, { cause: "the archive returned an empty continuation page" });
			}
			if (BigInt(page.next) <= BigInt(after)) {
				throw new LocalRefusal(invalid, { cause: "the archive cursor did not advance" });
			}
			after = page.next;
		}
	}
	/** Read one page of the records `filter` selects after the cursor. */
	async #read(filter: string, after: string): Promise<{ next: string; more: boolean; records: ArchiveRecord[] }> {
		const page: { next: string; more: boolean; records: { record: unknown }[] } = await this.#reader.read(
			filter,
			after,
			MAX_ARCHIVE_READ,
		);
		return {
			next: page.next,
			more: page.more,
			records: page.records.map(({ record }) => parseArchiveRecordDocument(record)),
		};
	}
	/** Read the records `filter` selects from this archive and `device` as one
	 * view, each with the source that keeps it. */
	async readTogether(
		device: ArchiveSource,
		filter: string,
	): Promise<{ record: ArchiveRecord; keeper: ArchiveSource }[]> {
		const view: { records: { record: unknown; keeper: number }[] } = await this.#reader.readTogether(
			device.#reader,
			filter,
		);
		return view.records.map(({ record, keeper }) => ({
			record: parseArchiveRecordDocument(record),
			keeper: keeper === 0 ? this : device,
		}));
	}
	file(record: ArchiveLine, index: number): HeldFile {
		this.#references++;
		const stop = new AbortController();
		let released = false;
		return {
			mime: record.attachments[index].mime,
			durable: true,
			ended: this.#ended,
			fetch: (progress) =>
				this.#reader.openAttachment(
					JSON.stringify(archiveRecordDocument(record)),
					index,
					progress,
					stop.signal,
				),
			release: () => {
				if (!released) {
					released = true;
					stop.abort();
					this.release();
				}
			},
		};
	}
}
export class ManagedHistory {
	readonly #page: RoomsPageContext;
	readonly #session: ManagedRoomsSession;
	readonly #report: (source: string, error: unknown) => void;
	#files: AttachedSessionFiles<PresentedFile> | null = null;
	#source: ArchiveSource | null = null;
	#device: ArchiveSource | null = null;
	#selection: string | null = null;
	#running: Promise<void> | null = null;
	#stop: (() => void) | null = null;
	#dirty = false;
	#topology = "";
	#closed = false;
	#epoch = 0;
	/** How many times the link was replaced. A reader opened over an earlier
	 * link answers no more, so one that arrives after the link it came over was
	 * replaced is freed and opened again. */
	#links = 0;
	#unavailable: string | null = null;
	readonly #hydrated = new Map<string, string>();
	constructor(
		page: RoomsPageContext,
		session: ManagedRoomsSession,
		report: (source: string, error: unknown) => void,
	) {
		this.#page = page;
		this.#session = session;
		this.#report = report;
	}
	unavailable(key: string): void {
		const current = this.#session.current;
		if (this.#closed || current?.intent.archive !== key || !this.#session.permits("readArchive")) return;
		this.#epoch++;
		this.#hydrated.clear();
		this.#target(current, "unavailable", managedText.archiveUnavailable);
		if (this.#unavailable !== key) toast(this.#page.projection, "failure", managedText.archiveUnavailable);
		this.#unavailable = key;
	}
	bindFiles(files: AttachedSessionFiles<PresentedFile>): void {
		this.#files = files;
	}
	start(): void {
		this.#stop = this.#session.subscribe(() => this.#changed());
		this.refresh();
	}
	#identity(): string {
		const snapshot = this.#session.current;
		if (snapshot == null || !this.#readable(snapshot)) return "unavailable";
		return JSON.stringify([
			this.#sourceIdentity(snapshot),
			snapshot.intent.conversations.map((row) => conversationIdentity(row)),
		]);
	}
	#readable(snapshot: WorkspaceSnapshot): boolean {
		return this.#session.permits("history") ||
			(snapshot.intent.archive != null && this.#session.permits("readArchive"));
	}
	#sourceIdentity(snapshot: WorkspaceSnapshot): string {
		return JSON.stringify([
			snapshot.intent.archive,
			snapshot.intent.historyErasure,
			this.#session.permits("history"),
			this.#session.permits("readArchive"),
			this.#session.permits("readFile"),
		]);
	}
	#target(snapshot: WorkspaceSnapshot, status: "connecting" | "connected" | "unavailable", error = ""): void {
		const target: ArchiveTargetView = snapshot.intent.archive == null
			? { kind: "owned", status, error }
			: this.#session.permits("readArchive")
			? { kind: "peer", status, error }
			: { kind: "peer", status: "denied", error: managedText.archiveReadPermission };
		setArchiveTarget(this.#page.projection, target);
	}
	#changed(): void {
		const topology = this.#identity();
		if (topology === this.#topology) return;
		this.#schedule();
	}
	/** The link to the session was replaced, so the archive readers held over
	 * it answer no more. They are chosen again over the new link. */
	relink(): void {
		this.#links++;
		this.#source?.release();
		this.#device?.release();
		this.#source = null;
		this.#device = null;
		this.#selection = null;
		this.refresh().catch(() => {
			// best-effort: a failed read is already reported and shown on the archive target.
		});
	}
	refresh(): Promise<void> {
		this.#epoch++;
		this.#hydrated.clear();
		return this.#schedule();
	}
	#schedule(): Promise<void> {
		if (this.#closed) return Promise.reject(new LocalRefusal("session-closed"));
		this.#topology = this.#identity();
		this.#dirty = true;
		if (this.#running != null) return this.#running;
		this.#running = this.#drain();
		// Observation and gap callbacks report failures here. Explicit retry
		// callers receive that same failure and can keep their recovery control.
		void this.#running.catch(() => {
			// best-effort: the history reporter and explicit retry caller already own this failure.
		});
		return this.#running;
	}
	async #drain(): Promise<void> {
		try {
			while (!this.#closed) {
				try {
					await this.#read();
					if (!this.#dirty) return;
				} catch (error) {
					this.#report(managedText.workspaceHistory, error);
					// A newer selection or explicit refresh owns another attempt.
					// An unchanged failed snapshot stays settled until one arrives.
					if (!this.#dirty) throw error;
				}
			}
		} finally {
			// Release the worker before its promise settles so a new request
			// either joins pending work or starts a worker of its own.
			this.#running = null;
		}
	}
	/** Whether `error` is a lost connection the link tells, in which case
	 * history shows nothing of it and reads again over the link that replaces
	 * it. A held reader's call is not one the link hears, so it asks the link
	 * whether it still answers, which a closed connection fails at once. */
	#linkLost(error: unknown): boolean {
		if (!this.#session.linkTells(error)) return false;
		this.#session.link?.probeIfSeen();
		return true;
	}
	async #read(): Promise<void> {
		while (this.#dirty && !this.#closed) {
			this.#dirty = false;
			const snapshot = this.#session.current;
			const epoch = this.#epoch;
			if (snapshot == null || !this.#readable(snapshot)) {
				if (snapshot != null) this.#target(snapshot, "unavailable");
				this.#source?.release();
				this.#device?.release();
				this.#device = null;
				this.#source = null;
				this.#selection = null;
				this.#hydrated.clear();
				continue;
			}
			const files = this.#session.permits("readFile");
			const peer = snapshot.intent.archive != null && this.#session.permits("readArchive");
			const selection = this.#sourceIdentity(snapshot);
			const links = this.#links;
			if (this.#source == null || selection !== this.#selection) {
				this.#target(snapshot, "connecting");
				let reader: RoomsManagedArchive;
				let device: RoomsManagedArchive | null = null;
				try {
					reader = await this.#session.request((workspace) =>
						peer ? workspace.selectedArchive(files) : workspace.deviceHistory(files)
					);
					if (peer && this.#session.permits("history")) {
						try {
							device = await this.#session.request((workspace) => workspace.deviceHistory(files));
						} catch (error) {
							reader.free();
							throw error;
						}
					}
				} catch (error) {
					const current = this.#session.current;
					if (this.#closed) return;
					if (current == null || selection !== this.#sourceIdentity(current) || links !== this.#links) {
						this.#dirty = true;
						continue;
					}
					if (this.#linkLost(error)) return;
					this.#target(snapshot, "unavailable", refusalText(error));
					throw error;
				}
				if (this.#closed) {
					reader.free();
					device?.free();
					return;
				}
				const current = this.#session.current;
				if (
					current == null || !this.#readable(current) || selection !== this.#sourceIdentity(current) ||
					links !== this.#links
				) {
					reader.free();
					device?.free();
					this.#dirty = true;
					continue;
				}
				this.#source?.release();
				this.#device?.release();
				this.#device = null;
				const ended = () => links !== this.#links;
				this.#source = new ArchiveSource(reader, ended);
				this.#device = device == null ? null : new ArchiveSource(device, ended);
				this.#selection = selection;
				this.#hydrated.clear();
			}
			const source = this.#source;
			const device = this.#device;
			const ids = new Set(snapshot.intent.conversations.map((row) => row.id));
			for (const id of this.#hydrated.keys()) if (!ids.has(id)) this.#hydrated.delete(id);
			const failures: unknown[] = [];
			let verified = false;
			for (const row of snapshot.intent.conversations) {
				const identity = conversationIdentity(row);
				if (this.#hydrated.get(row.id) === identity) continue;
				let records: ArchiveRecord[] = [];
				const original = convByPersistId(this.#page.projection, row.id);
				if (original == null) continue;
				const fresh = () => {
					const current = this.#session.current;
					const selected = conversationById(current, row.id);
					return !this.#closed && epoch === this.#epoch &&
						current != null && this.#readable(current) && selection === this.#sourceIdentity(current) &&
						selected != null &&
						identity === conversationIdentity(selected) &&
						convByPersistId(this.#page.projection, row.id)?.key === original.key;
				};
				projectAttachedHistoryRead(this.#page, original.key, { phase: "loading" });
				try {
					const filter = JSON.stringify({
						source: null,
						generation: null,
						kind: "line",
						conversationKind: row.kind,
						directory: row.directory,
						conversation: row.kind === "direct" && row.introduction != null
							? directHistoryId(row.directory, row.introduction.registration)
							: row.id,
						digest: null,
					});
					// One bounded view spine identifies each supplying reader. Files
					// capture that reader synchronously; no winner table survives here.
					const keepers = new Map<ArchiveRecord, ArchiveSource>();
					if (device != null) {
						const view = await source.readTogether(device, filter);
						for (const winner of view) {
							records.push(winner.record);
							keepers.set(winner.record, winner.keeper);
						}
					} else {
						records = await source.readAll(filter, fresh, "archive-invalid");
					}
					// Asked in the turn that marks the row read, so a refresh
					// that lands before it is never taken for done.
					if (!fresh()) {
						this.#dirty = !this.#closed;
						break;
					}
					projectAttachedHistoryRead(
						this.#page,
						original.key,
						{
							phase: "ready",
							records,
							local: !peer || device != null,
							peer,
							held: this.#files == null ? null : {
								files: this.#files,
								source: (record, index) => (keepers.get(record) ?? source).file(record, index),
							},
						},
					);
					this.#hydrated.set(row.id, identity);
					verified = true;
				} catch (error) {
					if (!fresh()) {
						this.#dirty = !this.#closed;
						break;
					}
					if (this.#linkLost(error)) return;
					projectAttachedHistoryRead(this.#page, original.key, {
						phase: "unavailable",
						error: refusalText(error),
					});
					this.#target(snapshot, "unavailable", refusalText(error));
					failures.push(error);
				}
			}
			if (failures.length !== 0) {
				throw new LocalRefusal("history-unavailable", { cause: failures });
			}
			const current = this.#session.current;
			if (
				this.#closed || epoch !== this.#epoch || current == null || !this.#readable(current) ||
				selection !== this.#sourceIdentity(current)
			) {
				this.#dirty = !this.#closed;
				continue;
			}
			if (snapshot.intent.archive == null || this.#unavailable !== snapshot.intent.archive || verified) {
				this.#unavailable = null;
				this.#target(snapshot, "connected");
			}
		}
	}
	async close(): Promise<void> {
		this.#closed = true;
		this.#stop?.();
		this.#stop = null;
		await this.#running?.catch(() => {
			// tolerant: a failed read is reported and holds no active call.
			// Shutdown releases both exact archive readers.
		});
		this.#source?.release();
		this.#device?.release();
		this.#source = null;
		this.#device = null;
	}
}
