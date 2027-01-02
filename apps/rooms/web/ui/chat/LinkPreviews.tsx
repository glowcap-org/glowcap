// Where link previews stand, beside a draft and under a message. Most pages a
// reader opens hold none, so the cards (`LinkPreviewCards.tsx`) load with the
// first link.
import { type ReactNode, useEffect } from "react";
import { linkPreviewLoading, linkPreviewsLabel } from "../../../lib/text/link_preview.ts";
import { arriving, kept } from "../behavior/lazy.ts";
import { useProgress } from "../behavior/presentation.ts";
import { LatePart, LoadingLine } from "../controls/Loading.tsx";
import { type DraftPreview, previewSelection } from "../state/chat/link_preview.ts";
import type { DraftKey } from "../state/chat/convs.ts";
import { useAppActs } from "../state/app_acts.ts";
import { useRoomsState } from "../state/use_state.ts";

const loadCards = kept(() => import("./LinkPreviewCards.tsx"));

const PreviewCard = arriving(loadCards, (module) => module.PreviewCard);
const MessagePreview = arriving(loadCards, (module) => module.MessagePreview);

/** Holds a draft preview's place. `children` is what its reader can do meanwhile. */
export function WaitingCard({ children }: { children?: ReactNode }) {
	return (
		<article className="link-preview-card loading" data-arrival="fade" aria-live="polite">
			{children}
			<LoadingLine said={linkPreviewLoading} />
		</article>
	);
}

const FETCH_SETTLE_MS = 300;

// Start the settle timer while the cards load. Keep one progress delay
// across the code download and the request for the page.
function DraftCard({ service, draft, preview }: { service: string; draft: DraftKey; preview: DraftPreview }) {
	const pending = preview.state === "offered" || preview.state === "fetching";
	const { id, attempt } = preview;
	const waiting = useProgress(pending, undefined, `${id}:${attempt}`);
	const app = useAppActs();
	useEffect(() => {
		if (!pending) return;
		const timer = setTimeout(() => app.loadPreview(draft, id, service), FETCH_SETTLE_MS);
		return () => clearTimeout(timer);
	}, [pending, app, draft, id, service]);
	return (
		<LatePart what={linkPreviewsLabel} wait={!pending || waiting ? <WaitingCard /> : null}>
			<PreviewCard service={service} draft={draft} preview={preview} waiting={waiting} />
		</LatePart>
	);
}

// Previews come from the page's Rooms server. A page with none shows the
// authored links as they are.
export function MessageLinkPreviews({ text, urls }: { text: string; urls: readonly string[] }) {
	const service = useRoomsState((state) => state.server?.base ?? null);
	const selected = previewSelection(text, urls);
	if (service == null || selected.length === 0) return null;
	return (
		<div className="link-preview-list message-link-previews" aria-label={linkPreviewsLabel}>
			{/* The authored link stands on its own, so a preview that cannot load takes no place. */}
			<LatePart what={linkPreviewsLabel} wait={null} broke={() => null}>
				{selected.map((url) => (
					<MessagePreview key={JSON.stringify([service, url])} service={service} url={url} />
				))}
			</LatePart>
		</div>
	);
}

export function DraftLinkPreviews(
	{ draft, previews }: { draft: DraftKey; previews: readonly DraftPreview[] },
) {
	const service = useRoomsState((state) => state.server?.base ?? null);
	if (service == null || previews.length === 0) return null;
	const shown = previews.filter((preview) => preview.state !== "removed");
	if (!shown.length) return null;
	return (
		<div className="link-preview-list draft-link-previews" aria-label={linkPreviewsLabel}>
			{shown.map((preview) => <DraftCard key={preview.id} service={service} draft={draft} preview={preview} />)}
		</div>
	);
}
