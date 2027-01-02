// Where link previews stand, beside a draft and under a message. Most pages a
// reader opens hold none, so the cards (`LinkPreviewCards.tsx`) load with the
// first link.
import type { ReactNode } from "react";
import { linkPreviewLoading, linkPreviewsLabel } from "../../../lib/text/link_preview.ts";
import { arriving, kept } from "../behavior/lazy.ts";
import { useProgress } from "../behavior/presentation.ts";
import { LatePart, LoadingLine } from "../controls/Loading.tsx";
import { type DraftPreview, previewSelection } from "../state/chat/link_preview.ts";
import type { DraftKey } from "../state/chat/convs.ts";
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

function DraftWait() {
	const shown = useProgress(true);
	return shown && <WaitingCard />;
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
	if (service == null || previews.every((preview) => preview.state === "removed")) return null;
	return (
		<div className="link-preview-list draft-link-previews" aria-label={linkPreviewsLabel}>
			<LatePart what={linkPreviewsLabel} wait={<DraftWait />}>
				{previews.map((preview) => (
					<PreviewCard key={preview.id} service={service} draft={draft} preview={preview} />
				))}
			</LatePart>
		</div>
	);
}
