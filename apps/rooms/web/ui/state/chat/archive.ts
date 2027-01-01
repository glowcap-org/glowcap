// Presentation rows for read-only archive facets another member handed over.
// Live references and their sessions remain in session/lines/archive_shares.ts.

import type { ArchiveShareView } from "./archive_model.ts";
import type { RoomsStore } from "../store.ts";

export function patchArchiveShare(
	store: RoomsStore,
	id: string,
	patch: Partial<Omit<ArchiveShareView, "id">>,
): void {
	const shares = store.get().archiveShares;
	if (!shares.some((share) => share.id === id)) return;
	store.set({ archiveShares: shares.map((share) => share.id === id ? { ...share, ...patch } : share) });
}
