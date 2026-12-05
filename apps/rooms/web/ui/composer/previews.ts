// The page's link preview requests, which outlive the composers that show them.
import * as store from "../store.ts";
import type { PageProjection } from "../store/projection.ts";
import type { DraftKey } from "../store/convs.ts";
import { fetchPreview, previewFailure } from "../link_preview.ts";

/** The preview requests one page holds, keyed by draft key, preview id and
 * attempt, at most one per preview attempt. A request is released when it
 * answers, whether the store takes its answer or refuses it. A request whose
 * preview left its draft by an edit or a send runs out and the store refuses
 * its answer. */
export interface DraftPreviewRequests {
	/** Start the request for a preview that is offered, or fetching with no
	 * request held for its attempt. Any other preview is left as it is. */
	load(key: DraftKey, id: number, service: string): void;
	/** Abort the request held for the preview's current attempt, before a
	 * remove or a retry changes that attempt. */
	abort(key: DraftKey, id: number): void;
}

export function draftPreviewRequests(projection: PageProjection): DraftPreviewRequests {
	const held = new Map<string, AbortController>();
	const slot = (key: DraftKey, id: number, attempt: number) => `${key}\n${id}\n${attempt}`;
	const previewOf = (key: DraftKey, id: number) =>
		store.draftFor(projection, key).previews.find((preview) => preview.id === id);
	return {
		load(key, id, service) {
			const preview = previewOf(key, id);
			if (preview?.state === "fetching" && held.has(slot(key, id, preview.attempt))) return;
			const started = store.startDraftPreview(projection, key, id);
			if (started == null) return;
			const { url, attempt } = started;
			const name = slot(key, id, attempt);
			const abort = new AbortController();
			held.set(name, abort);
			const answered = (outcome: Parameters<typeof store.settleDraftPreview>[4]) => {
				if (held.get(name) === abort) held.delete(name);
				store.settleDraftPreview(projection, key, id, attempt, outcome);
			};
			// Only remove and retry abort a request. Each moves its preview off this
			// attempt in the same turn, so the store refuses the aborted answer.
			void fetchPreview(service, url, abort.signal, attempt > 0).then(
				(metadata) => answered({ state: "ready", metadata }),
				(error: unknown) => answered({ state: "failed", failure: previewFailure(error) }),
			);
		},
		abort(key, id) {
			const preview = previewOf(key, id);
			if (preview == null) return;
			const name = slot(key, id, preview.attempt);
			held.get(name)?.abort();
			held.delete(name);
		},
	};
}
