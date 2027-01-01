// The workspaces this browser keeps, which of them a tab has open, and
// deleting one.
//
// The list comes from storage without opening any workspace. Whether one is
// open comes from the lock its Store holds for as long as a tab has it open,
// and listing held locks takes none. Deleting takes that same lock, so a
// workspace a tab holds refuses and keeps everything.

import { useEffect, useRef, useState } from "react";
import * as application from "../../rust/application.ts";
import { useRoomsStore } from "../../state/use_state.ts";
import { noteTrouble } from "../../state/view/trouble.ts";
import { failureView, refusalText, renderFailure, reworded } from "../../../../lib/text/failure.ts";
import { deletingWorkspace, type WorkspaceDataGap } from "../../../../lib/text/saved_workspaces.ts";
import { savedWorkspaceTitle } from "../../../../lib/text/session.ts";
import { forgetWorkspaceMarks, markWorkspaceDeletion, workspaceMarks } from "./workspace_marks.ts";

export interface WorkspaceInventory {
	readonly ready: boolean;
	readonly ids: readonly string[];
	readonly dataGaps: ReadonlyMap<string, WorkspaceDataGap>;
	readonly held: ReadonlySet<string>;
	readonly deleting: ReadonlySet<string>;
}

interface BrowserInventory {
	readonly stores: ReadonlySet<string> | null;
	readonly held: ReadonlySet<string>;
}

/** List committed Stores and the locks they hold without opening either. */
async function browserInventory(report: (error: unknown) => void): Promise<BrowserInventory> {
	const { RoomsBrowserData } = application.applicationModule();
	const [stores, locks] = await Promise.allSettled([
		RoomsBrowserData.savedWorkspaces(),
		RoomsBrowserData.openWorkspaces(),
	]);
	if (stores.status === "rejected") report(stores.reason);
	if (locks.status === "rejected") report(locks.reason);
	return {
		stores: stores.status === "fulfilled" ? new Set(stores.value) : null,
		held: new Set(locks.status === "fulfilled" ? locks.value : []),
	};
}

function workspaceInventory(browser: BrowserInventory, owners: ReadonlySet<string> | null): WorkspaceInventory {
	const { saved, starting, deleting } = workspaceMarks();
	const ids = new Set([...(browser.stores ?? []), ...saved, ...starting, ...deleting, ...(owners ?? [])]);
	const dataGaps = new Map<string, WorkspaceDataGap>();
	for (const id of ids) {
		if (starting.has(id) && !saved.has(id)) dataGaps.set(id, "setup-interrupted");
		else if ((browser.stores != null && !browser.stores.has(id)) || (owners != null && !owners.has(id))) {
			dataGaps.set(id, "missing");
		}
	}
	return { ready: true, ids: [...ids].sort(), dataGaps, held: browser.held, deleting };
}

interface OwnerReader {
	accept(ids: readonly string[]): void;
	refuse(error: unknown): void;
}

const ownerReaders = new Set<OwnerReader>();
let readingOwners = false;

/** A queued IndexedDB open can outlive the chooser. Share the native request
 * and let each chooser detach its callback when it closes. */
function readWorkspaceOwners(reader: OwnerReader): () => void {
	ownerReaders.add(reader);
	if (!readingOwners) {
		readingOwners = true;
		const finish = (deliver: (reader: OwnerReader) => void) => {
			readingOwners = false;
			const readers = [...ownerReaders];
			ownerReaders.clear();
			readers.forEach(deliver);
		};
		void application.applicationModule().RoomsBrowserData.savedWorkspaceOwners().then(
			(ids) => finish((reader) => reader.accept(ids)),
			(error) => finish((reader) => reader.refuse(error)),
		);
	}
	return () => ownerReaders.delete(reader);
}

/** Delete workspace `id` from this browser: its data, then what the page
 * marked about it. An empty string once it is gone, and otherwise the refusal
 * to show. A retry finishes whatever a refusal left. */
export async function deleteWorkspace(id: string, onBlocked: () => void): Promise<string> {
	try {
		await application.applicationModule().RoomsBrowserData.deleteWorkspace(
			id,
			() => {
				const refused = markWorkspaceDeletion(id);
				if (refused != null) throw refused;
			},
			onBlocked,
			() => {
				const refused = forgetWorkspaceMarks(id);
				if (refused != null) throw refused;
			},
		);
		return "";
	} catch (error) {
		return renderFailure(reworded(failureView(error), deletingWorkspace));
	}
}

const EMPTY: WorkspaceInventory = {
	ready: false,
	ids: [],
	dataGaps: new Map(),
	held: new Set(),
	deleting: new Set(),
};

/** The fast inventory stays usable even when opening the history database
 * to check for private metadata queues behind another IndexedDB operation. */
export function useWorkspaceInventory(active: boolean) {
	const store = useRoomsStore();
	const [inventory, setInventory] = useState(EMPTY);
	const refresh = useRef<((retired?: string) => void) | null>(null);
	useEffect(() => {
		if (!active) return;
		let present = true;
		let browser: BrowserInventory | null = null;
		let owners: ReadonlySet<string> | null = null;
		const retired = new Set<string>();
		const report = (error: unknown) => noteTrouble(store, savedWorkspaceTitle, refusalText(error));
		const publish = () => {
			if (!present || browser == null) return;
			const snapshot = workspaceInventory(browser, owners);
			setInventory({ ...snapshot, ids: snapshot.ids.filter((id) => !retired.has(id)) });
		};
		const read = <T>(load: () => Promise<T>, accept: (next: T) => boolean) => {
			let reading = false;
			let again = false;
			return async function refresh() {
				if (reading) {
					again = true;
					return;
				}
				reading = true;
				try {
					const next = await load();
					if (present && !again && accept(next)) publish();
				} catch (error) {
					report(error);
				} finally {
					reading = false;
					if (present && again) {
						again = false;
						void refresh();
					}
				}
			};
		};
		const readBrowser = read(() => browserInventory(report), (next) => {
			browser = next;
			return true;
		});
		const reader: OwnerReader = {
			accept(next) {
				stopOwners = undefined;
				if (owners != null && owners.size === next.length && next.every((id) => owners?.has(id))) return;
				owners = new Set(next);
				publish();
			},
			refuse(error) {
				stopOwners = undefined;
				report(error);
			},
		};
		let stopOwners: (() => void) | undefined;
		const focused = () => {
			void readBrowser();
			stopOwners ??= readWorkspaceOwners(reader);
		};
		const visible = () => {
			if (document.visibilityState === "visible") focused();
		};
		refresh.current = (deleted) => {
			if (deleted != null) retired.add(deleted);
			focused();
		};
		focused();
		addEventListener("focus", focused);
		document.addEventListener("visibilitychange", visible);
		return () => {
			present = false;
			stopOwners?.();
			refresh.current = null;
			removeEventListener("focus", focused);
			document.removeEventListener("visibilitychange", visible);
		};
	}, [active, store]);
	return {
		inventory,
		settled(id: string, deleted: boolean) {
			if (deleted) setInventory((kept) => ({ ...kept, ids: kept.ids.filter((other) => other !== id) }));
			refresh.current?.(deleted ? id : undefined);
		},
	};
}
