// Presentation-resource cleanup. Rust file holders already settle session closure.
import type { RoomsStore } from "../state/store.ts";
import { noteTrouble } from "../state/view/trouble.ts";
import { refusalText } from "../../../lib/text/failure.ts";

export function settleViewCleanup(store: RoomsStore, label: string, cleanup: () => void): void {
	try {
		cleanup();
	} catch (error) {
		noteTrouble(store, label, refusalText(error));
	}
}
