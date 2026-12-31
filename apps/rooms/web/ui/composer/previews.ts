// The page's link preview requests, which outlive the composers that show them.
import { type AfterClock, realTimers } from "../behavior/after_clock.ts";
import * as store from "../store.ts";
import type { PageProjection } from "../store/projection.ts";
import type { DraftKey } from "../store/convs.ts";
import { type DraftPreview, fetchPreview, previewFailure } from "../content/link_preview.ts";
import { LINK_PREVIEW_FETCH_TIMEOUT_MS, SERVER_ANSWER_TIMEOUT_MS } from "../application_data.ts";

/** How long the page holds one preview request: the Rooms server's bound on
 * its work, then the page's wait for any answer from that server. */
const PREVIEW_DEADLINE_MS = LINK_PREVIEW_FETCH_TIMEOUT_MS + SERVER_ANSWER_TIMEOUT_MS;

/** The preview requests one page holds, at most one per preview attempt. A
 * request is held while its draft holds that preview fetching at that attempt.
 * A store change that moves the preview off it, by a remove, an edit or a send,
 * or that moves the page off the request's Rooms server, aborts and releases
 * the request. A request unanswered at `PREVIEW_DEADLINE_MS` is aborted and
 * settles failed. An answer settles only a request still held,
 * so a failed preview holds none and its retry aborts nothing. */
interface DraftPreviewRequests {
	/** The timer names the server selected when it started. Ignore it if
	 * the page has since moved to a different server. */
	load(key: DraftKey, id: number, service: string): void;
}

interface Held {
	readonly key: DraftKey;
	/** The Rooms server the request went to. */
	readonly service: string;
	readonly abort: AbortController;
	/** Calls off the request's deadline. */
	readonly cancel: () => void;
}

export function draftPreviewRequests(projection: PageProjection, clock: AfterClock = realTimers): DraftPreviewRequests {
	const held = new Map<DraftPreview, Held>();
	const release = (preview: DraftPreview, request: Held) => {
		held.delete(preview);
		request.cancel();
	};
	const owns = (key: DraftKey, preview: DraftPreview, service: string) =>
		projection.get().server?.base === service && store.draftFor(projection, key).previews.includes(preview);

	projection.api.subscribe((state, prior) => {
		if (held.size === 0 || (state.drafts === prior.drafts && state.server === prior.server)) return;
		for (const [preview, request] of held) {
			if (owns(request.key, preview, request.service)) continue;
			release(preview, request);
			request.abort.abort();
		}
	});
	return {
		load(key, id, service) {
			if (projection.get().server?.base !== service) return;
			const started = store.startDraftPreview(projection, key, id);
			// Publishing "fetching" can synchronously change the draft or its server.
			if (started == null || held.has(started) || !owns(key, started, service)) return;
			const { url, attempt } = started;
			const abort = new AbortController();
			// The deadline is armed last, so a clock that runs it at once finds every name it reads.
			let disarm = () => {};
			const request: Held = { key, service, abort, cancel: () => disarm() };
			const answered = (outcome: Parameters<typeof store.settleDraftPreview>[4]) => {
				if (held.get(started) !== request) return;
				release(started, request);
				store.settleDraftPreview(projection, key, id, attempt, outcome);
			};
			held.set(started, request);
			disarm = clock.after(PREVIEW_DEADLINE_MS, () => {
				abort.abort();
				answered({ state: "failed", failure: previewFailure(abort.signal.reason) });
			});
			void fetchPreview(service, url, abort.signal, attempt > 0).then(
				(metadata) => answered({ state: "ready", metadata }),
				(error: unknown) => answered({ state: "failed", failure: previewFailure(error) }),
			);
		},
	};
}
