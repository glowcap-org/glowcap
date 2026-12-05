// The page's link preview requests, which outlive the composers that show them.
import * as store from "../store.ts";
import type { PageProjection } from "../store/projection.ts";
import type { DraftKey } from "../store/convs.ts";
import { fetchPreview, previewFailure } from "../link_preview.ts";

/** The preview requests one page holds, at most one per preview attempt. A
 * request is held while its draft holds that preview fetching at that attempt.
 * A store change that moves the preview off it, by a remove, a retry, an edit
 * or a send, aborts and releases the request, and an answer settles only a
 * request still held. */
export interface DraftPreviewRequests {
	/** Start the request for a preview that is offered, or fetching with no
	 * request held for its attempt on `service`. A request held on another
	 * service is aborted first. Any other preview is left as it is. */
	load(key: DraftKey, id: number, service: string): void;
	/** Abort the request held for the preview's current attempt, before a
	 * retry changes that attempt. */
	abort(key: DraftKey, id: number): void;
}

interface Held {
	readonly key: DraftKey;
	readonly id: number;
	readonly attempt: number;
	/** The Rooms server the request went to. */
	readonly service: string;
	readonly abort: AbortController;
}

export function draftPreviewRequests(projection: PageProjection): DraftPreviewRequests {
	const held = new Map<string, Held>();
	const slot = (key: DraftKey, id: number, attempt: number) => `${key}\n${id}\n${attempt}`;
	const previewOf = (key: DraftKey, id: number) =>
		store.draftFor(projection, key).previews.find((preview) => preview.id === id);
	// The page's controller lives as long as its page, so this follower is never stopped.
	projection.subscribe(() => {
		if (held.size === 0) return;
		for (const [name, request] of held) {
			const preview = previewOf(request.key, request.id);
			if (preview?.state === "fetching" && preview.attempt === request.attempt) continue;
			held.delete(name);
			request.abort.abort();
		}
	});
	return {
		load(key, id, service) {
			const preview = previewOf(key, id);
			const holding = preview?.state === "fetching" ? held.get(slot(key, id, preview.attempt)) : undefined;
			if (holding?.service === service) return;
			if (holding != null) {
				held.delete(slot(key, id, holding.attempt));
				holding.abort.abort();
			}
			const started = store.startDraftPreview(projection, key, id);
			if (started == null) return;
			const { url, attempt } = started;
			const name = slot(key, id, attempt);
			const request: Held = { key, id, attempt, service, abort: new AbortController() };
			held.set(name, request);
			const answered = (outcome: Parameters<typeof store.settleDraftPreview>[4]) => {
				if (held.get(name) !== request) return;
				held.delete(name);
				store.settleDraftPreview(projection, key, id, attempt, outcome);
			};
			void fetchPreview(service, url, request.abort.signal, attempt > 0).then(
				(metadata) => answered({ state: "ready", metadata }),
				(error: unknown) => answered({ state: "failed", failure: previewFailure(error) }),
			);
		},
		abort(key, id) {
			const preview = previewOf(key, id);
			if (preview == null) return;
			const name = slot(key, id, preview.attempt);
			held.get(name)?.abort.abort();
			held.delete(name);
		},
	};
}
