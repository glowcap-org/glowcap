// What a link's preview draws: the card beside a draft, which asks for its page
// and can be put aside, and the card under a message already sent. They load
// with the first link (`LinkPreviews.tsx`).
import { useEffect, useState } from "react";
import { linkPreviewRemove, linkPreviewRetry } from "../../../lib/text/link_preview.ts";
import { watchPreview } from "./message_preview.ts";
import { useRoomsStore } from "../state/use_state.ts";
import { useAppActs } from "../state/app_acts.ts";
import type { DraftKey } from "../state/chat/convs.ts";
import { Button } from "../controls/Button.tsx";
import { IconButton } from "../controls/IconButton.tsx";
import { Said } from "../controls/Said.tsx";
import { fillIn } from "../behavior/motion.ts";
import { type DraftPreview, type OpenGraphMetadata, previewHost, previewImageUrl } from "../state/chat/link_preview.ts";
import { RowChange } from "../message/log_row.ts";
import { WaitingCard } from "./LinkPreviews.tsx";

/** A ready card: the host it opens, then what the page says about itself. The
 * host is read from the address the card opens, never from the page, so a
 * page cannot name another place. */
export function PreviewLink(
	{ service, url, metadata }: {
		service: string;
		url: string;
		metadata: OpenGraphMetadata;
	},
) {
	const [visible, setVisible] = useState(true);
	const image = metadata.images[0];
	return (
		<a href={url} target="_blank" rel="noopener noreferrer">
			<span className="link-preview-copy">
				<small>
					<bdi dir="ltr">{previewHost(url)}</bdi>
				</small>
				{metadata.title && <strong>{metadata.title}</strong>}
				{metadata.description && <span>{metadata.description}</span>}
			</span>
			{visible && image && (
				<img
					src={previewImageUrl(service, image.url)}
					alt={image.alt ?? ""}
					width={image.width}
					height={image.height}
					loading="lazy"
					decoding="async"
					onLoad={(event) => fillIn(event.currentTarget, .45)}
					onError={() => setVisible(false)}
				/>
			)}
		</a>
	);
}

export function PreviewCard(
	{ service, draft, preview, waiting }: { waiting: boolean; service: string; draft: DraftKey; preview: DraftPreview },
) {
	const app = useAppActs();
	const { id } = preview;
	const remove = (
		<IconButton
			className="link-preview-remove"
			icon="close"
			label={linkPreviewRemove}
			size="small"
			variant="solid"
			shape="circle"
			onClick={() => app.removePreview(draft, id)}
		/>
	);

	if (preview.state === "ready") {
		return (
			<article className="link-preview-card ready" data-arrival="fade">
				{remove}
				<PreviewLink service={service} url={preview.url} metadata={preview.metadata} />
			</article>
		);
	}
	if (preview.state === "failed") {
		return (
			<article className="link-preview-card failed" data-arrival="fade">
				{remove}
				<div className="link-preview-failure">
					<Said kind="failure" announced={false}>{preview.failure.summary}</Said>
					{preview.failure.action && <span>{preview.failure.action}</span>}
				</div>
				{preview.failure.retry !== "never" && (
					<Button
						variant="quiet"
						className="link-preview-retry"
						onClick={() => app.retryPreview(draft, id)}
					>
						{linkPreviewRetry}
					</Button>
				)}
			</article>
		);
	}
	return waiting ? <WaitingCard>{remove}</WaitingCard> : null;
}

export function MessagePreview({ service, url }: { service: string; url: string }) {
	const [metadata, setMetadata] = useState<OpenGraphMetadata | null>(null);
	const here = metadata != null;
	const store = useRoomsStore();
	useEffect(() => watchPreview(store, service, url, setMetadata), [store, service, url]);
	// It makes the message taller, and the lines around it travel to make room.
	return (
		<>
			<RowChange of={here} />
			{here && (
				<article className="link-preview-card ready" data-arrival="fade">
					<PreviewLink service={service} url={url} metadata={metadata} />
				</article>
			)}
		</>
	);
}
