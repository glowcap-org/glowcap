import { useProgress } from "../behavior/presentation.ts";
import { useEffect, useState } from "react";
import {
	linkPreviewLoading,
	linkPreviewRemove,
	linkPreviewRetry,
	linkPreviewsLabel,
} from "../../../lib/text/link_preview.ts";
import { useAppActs } from "../state/app_acts.ts";
import { useRoomsState } from "../state/use_state.ts";
import type { DraftKey } from "../state/chat/convs.ts";
import { Button } from "../controls/Button.tsx";
import { IconButton } from "../controls/IconButton.tsx";
import { Said } from "../controls/Said.tsx";
import { useFilledIn } from "../live/filled_in.ts";
import { fillIn } from "../behavior/motion.ts";
import {
	type DraftPreview,
	fetchPreview,
	type OpenGraphMetadata,
	previewHost,
	previewImageUrl,
	previewSelection,
} from "../state/chat/link_preview.ts";
import { RowChange } from "../message/log_row.ts";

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

function PreviewCard(
	{ service, draft, preview }: { service: string; draft: DraftKey; preview: DraftPreview },
) {
	const waiting = useProgress(
		preview.state === "offered" || preview.state === "fetching",
		undefined,
		`${preview.id}:${preview.attempt}`,
	);
	const app = useAppActs();
	const arriving = useFilledIn<HTMLElement>(preview.state, .65);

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
			<article className="link-preview-card ready" ref={arriving} data-arrival="fade">
				{remove}
				<PreviewLink service={service} url={preview.url} metadata={preview.metadata} />
			</article>
		);
	} else if (preview.state === "failed") {
		card = (
			<article className="link-preview-card failed" ref={arriving} data-arrival="fade">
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
		card = (
			<article className="link-preview-card loading" ref={arriving} data-arrival="fade" aria-live="polite">
				{remove}
				<span>{linkPreviewLoading}</span>
			</article>
		);
	}
	return (
		<>
			{effect}
			{card}
		</>
	);
}

function MessagePreview({ service, url }: { service: string; url: string }) {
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
	const arriving = useFilledIn<HTMLElement>(here, .65);
	// It makes the message taller, and the lines around it travel to make room.
	return (
		<>
			<RowChange of={here} />
			{here && (
				<article className="link-preview-card ready" ref={arriving} data-arrival="fade">
					<PreviewLink service={service} url={url} metadata={metadata} />
				</article>
			)}
		</>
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
			{selected.map((url) => <MessagePreview key={url} service={service} url={url} />)}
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
			{previews.map((preview) => (
				<PreviewCard key={preview.id} service={service} draft={draft} preview={preview} />
			))}
		</div>
	);
}
