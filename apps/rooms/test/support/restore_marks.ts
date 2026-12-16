// Marks of words given back over storage a test holds, in place of the
// browser's, with no other tab to hear from unless the test speaks for one.
import type { PageStorage } from "../../web/ui/page_storage.ts";
import {
	type Given,
	RestoreMarks,
	type ReturnedKind,
	type StorageChanges,
} from "../../web/ui/session/managed/restore_marks.ts";

/** Storage over `held` that counts its reads. */
export function memoryStorage(held = new Map<string, string>()) {
	const count = { reads: 0 };
	const storage: PageStorage = {
		read: (key) => {
			count.reads++;
			return held.get(key) ?? null;
		},
		readOrRefuse: (key) => held.get(key) ?? null,
		write: (key, value) => {
			held.set(key, value);
			return null;
		},
		remove: (key) => {
			held.delete(key);
			return null;
		},
		removeIf: () => null,
		keys: () => {
			count.reads++;
			return [...held.keys()];
		},
	};
	return { storage, count, held };
}

/** No other tab writes the storage. */
export const noOtherTab: StorageChanges = () => () => {};

/** The workspace whose marks a test's own storage holds. */
export const WORKSPACE = "test-workspace";

/** Marks over fresh storage of this test's own. */
export function memoryMarks(): RestoreMarks {
	return new RestoreMarks(WORKSPACE, memoryStorage().storage, noOtherTab);
}

/** What the send `operation` gave back: `words`, of `kind`, with `files` files. */
export function given(operation: string, words: string, kind: ReturnedKind = "uncertain", files = 0): Given {
	return { operation, kind, words, files };
}
