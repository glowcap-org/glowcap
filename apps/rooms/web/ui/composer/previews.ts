// The page's link preview requests, which outlive the composers that show them.
import * as store from "../store.ts";
import type { PageProjection } from "../store/projection.ts";
import type { DraftKey } from "../store/convs.ts";
import { fetchPreview, previewFailure } from "../link_preview.ts";
import { LINK_PREVIEW_FETCH_TIMEOUT_MS, SERVER_ANSWER_TIMEOUT_MS } from "../application_data.ts";

/** How long the page holds one preview request: the Rooms server's bound on
 * its work, then the page's wait for any answer from that server. */
export const PREVIEW_DEADLINE_MS = LINK_PREVIEW_FETCH_TIMEOUT_MS + SERVER_ANSWER_TIMEOUT_MS;

/** The clock a request's deadline waits on. `after` answers the way to call it off. */
interface PreviewClock {
	after(ms: number, run: () => void): () => void;
}

const timers: PreviewClock = {
	after(ms, run) {
		const timer = setTimeout(run, ms);
		return () => clearTimeout(timer);
	},
};

/** The preview requests one page holds, at most one per preview attempt. A
 * request is held while its draft holds that preview fetching at that attempt.
 * A store change that moves the preview off it, by a remove, an edit or a send,
 * or that moves the page off the request's Rooms server, aborts and releases
 * the request. A request unanswered at `PREVIEW_DEADLINE_MS` is aborted and
 * settles failed. An answer settles only a request still held,
 * so a failed preview holds none and its retry aborts nothing. */
export interface DraftPreviewRequests {
	/** Start the request for a preview that is offered, or fetching with no
	 * request held for its attempt on `service`. A request held on another
	 * service is aborted first. Any other preview is left as it is. */
	load(key: DraftKey, id: number, service: string): void;
}

interface Held {
	readonly key: DraftKey;
	readonly id: number;
	readonly attempt: number;
	/** The Rooms server the request went to. */
	readonly service: string;
	readonly abort: AbortController;
	/** Calls off the request's deadline. */
	readonly cancel: () => void;
}

export function draftPreviewRequests(projection: PageProjection, clock = timers): DraftPreviewRequests {
	const held = new Map<string, Held>();
	const release = (name: string, request: Held) => {
		held.delete(name);
		request.cancel();
	};
	const slot = (key: DraftKey, id: number, attempt: number) => `${key}\n${id}\n${attempt}`;
	const previewOf = (key: DraftKey, id: number) =>
		store.draftFor(projection, key).previews.find((preview) => preview.id === id);
	// The page's controller lives as long as its page, so this follower is never stopped.
	projection.subscribe(() => {
		if (held.size === 0) return;
		const service = projection.get().server?.base;
		for (const [name, request] of held) {
			const preview = previewOf(request.key, request.id);
			const waiting = preview?.state === "fetching" && preview.attempt === request.attempt;
			if (waiting && request.service === service) continue;
			release(name, request);
			request.abort.abort();
		}
	});
	return {
		load(key, id, service) {
			const preview = previewOf(key, id);
			const holding = preview?.state === "fetching" ? held.get(slot(key, id, preview.attempt)) : undefined;
			if (holding?.service === service) return;
			if (holding != null) {
				release(slot(key, id, holding.attempt), holding);
				holding.abort.abort();
			}
			const started = store.startDraftPreview(projection, key, id);
			if (started == null) return;
			const { url, attempt } = started;
			const name = slot(key, id, attempt);
			const abort = new AbortController();
			const expired = () => {
				abort.abort();
				answered({ state: "failed", failure: previewFailure(abort.signal.reason) });
			};
			const request: Held = {
				key,
				id,
				attempt,
				service,
				abort,
				cancel: clock.after(PREVIEW_DEADLINE_MS, expired),
			};
			held.set(name, request);
			const answered = (outcome: Parameters<typeof store.settleDraftPreview>[4]) => {
				if (held.get(name) !== request) return;
				release(name, request);
				store.settleDraftPreview(projection, key, id, attempt, outcome);
			};
			void fetchPreview(service, url, abort.signal, attempt > 0).then(
				(metadata) => answered({ state: "ready", metadata }),
				(error: unknown) => answered({ state: "failed", failure: previewFailure(error) }),
			);
		},
	};
}
