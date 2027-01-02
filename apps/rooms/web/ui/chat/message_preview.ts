// Delivered messages can repeat a link throughout a log. Share only the
// outstanding read. Drafts own their own retry and refresh policy.
import type { RoomsStore } from "../state/store.ts";
import { fetchPreview, type OpenGraphMetadata } from "../state/chat/link_preview.ts";

type Show = (metadata: OpenGraphMetadata) => void;
interface Read {
	controller: AbortController;
	listeners: Set<Show>;
}
const pending = new WeakMap<RoomsStore, Map<string, Read>>();

export function watchPreview(store: RoomsStore, service: string, url: string, show: Show): () => void {
	const reads = pending.get(store) ?? new Map<string, Read>();
	const key = JSON.stringify([service, url]);
	let read = reads.get(key);
	if (read == null) {
		pending.set(store, reads);
		const controller = new AbortController();
		const listeners = new Set<Show>();
		read = { controller, listeners };
		reads.set(key, read);
		// A replacement may start before the aborted request settles.
		const finish = (answer?: OpenGraphMetadata) => {
			if (controller.signal.aborted) return;
			reads.delete(key);
			if (answer != null) {
				for (const listener of listeners) listener(answer);
			}
			listeners.clear();
		};
		// tolerant: the authored link stands on its own if a preview is refused.
		void fetchPreview(service, url, controller.signal).then(finish, () => finish());
	}
	const { controller, listeners } = read;
	listeners.add(show);
	return () => {
		if (!listeners.delete(show) || listeners.size !== 0) return;
		reads.delete(key);
		controller.abort();
	};
}
