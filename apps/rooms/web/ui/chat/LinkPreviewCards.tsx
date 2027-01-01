// What a link's preview draws: the card beside a draft, which asks for its page
// and can be put aside, and the card under a message already sent. They load
// with the first link (`LinkPreviews.tsx`).
import { useProgress } from "../behavior/presentation.ts";
import { useEffect, useState } from "react";
import { linkPreviewRemove, linkPreviewRetry } from "../../../lib/text/link_preview.ts";
import { useAppActs } from "../state/app_acts.ts";
import type { DraftKey } from "../state/chat/convs.ts";
import { Button } from "../controls/Button.tsx";
import { IconButton } from "../controls/IconButton.tsx";
import { Said } from "../controls/Said.tsx";
import { fillIn } from "../behavior/motion.ts";
import {
	type DraftPreview,
	fetchPreview,
	type OpenGraphMetadata,
	previewHost,
	previewImageUrl,
} from "../state/chat/link_preview.ts";
import { RowChange } from "../message/log_row.ts";
import { WaitingCard } from "./LinkPreviews.tsx";

const FETCH_SETTLE_MS = 300;

function PreviewImage({ service, image }: { service: string; image: OpenGraphMetadata["images"][number] }) {
	const [visible, setVisible] = useState(true);
	if (!visible) return null;
	return (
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
	);
}

/** Asks the app to load a preview after a short delay. The app
 * owns the request, so unmounting only clears the timer. */
function PreviewEffect({ service, draft, id }: { service: string; draft: DraftKey; id: number }) {
	const app = useAppActs();
	useEffect(() => {
		const timer = setTimeout(() => app.loadPreview(draft, id, service), FETCH_SETTLE_MS);
		return () => clearTimeout(timer);
	}, [app, service, draft, id]);
	return null;
}

/** A ready card: the host it opens, then what the page says about itself. The
 * host is read from the address the card opens, never from the page, so a
 * page cannot name another place. */
export function PreviewLink(
	{ service, url, metadata }: { service: string; url: string; metadata: OpenGraphMetadata },
) {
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
			{image !== undefined && <PreviewImage service={service} image={image} />}
		</a>
	);
}

export function PreviewCard(
	{ service, draft, preview }: { service: string; draft: DraftKey; preview: DraftPreview },
) {
	const waiting = useProgress(
		preview.state === "offered" || preview.state === "fetching",
		undefined,
		`${preview.id}:${preview.attempt}`,
	);
	const app = useAppActs();

	if (preview.state === "removed") return null;
	const effect = (preview.state === "offered" || preview.state === "fetching") && (
		<PreviewEffect service={service} draft={draft} id={preview.id} />
	);
	const remove = (
		<IconButton
			className="link-preview-remove"
			icon="close"
			label={linkPreviewRemove}
			size="small"
			variant="solid"
			shape="circle"
			onClick={() => app.removePreview(draft, preview.id)}
		/>
	);
	let card = null;
	if (preview.state === "ready") {
		card = (
			<article className="link-preview-card ready" data-arrival="fade">
				{remove}
				<PreviewLink service={service} url={preview.url} metadata={preview.metadata} />
			</article>
		);
	} else if (preview.state === "failed") {
		card = (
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
						onClick={() => app.retryPreview(draft, preview.id)}
					>
						{linkPreviewRetry}
					</Button>
				)}
			</article>
		);
	} else if (waiting) {
		card = <WaitingCard>{remove}</WaitingCard>;
	}
	return (
		<>
			{effect}
			{card}
		</>
	);
}

export function MessagePreview({ service, url }: { service: string; url: string }) {
	const [metadata, setMetadata] = useState<OpenGraphMetadata | null>(null);
	const here = metadata != null;
	useEffect(() => {
		if (here) return;
		const abort = new AbortController();
		fetchPreview(service, url, abort.signal).then(
			(read) => {
				if (!abort.signal.aborted) setMetadata(read);
			},
			// tolerant: the authored link stands on its own, so a refused preview takes no place.
			() => {},
		);
		return () => abort.abort();
	}, [here, service, url]);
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
