import { useProgress } from "../presentation.ts";
import { useEffect, useState } from "react";
import {
	linkPreviewLoading,
	linkPreviewRemove,
	linkPreviewRetry,
	linkPreviewsLabel,
} from "../../../lib/text/link_preview.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useRoomsState } from "../hooks.ts";
import type { DraftKey } from "../store/convs.ts";
import { Button } from "../Button.tsx";
import { IconButton } from "../IconButton.tsx";
import { useFilledIn } from "../live/filled_in.ts";
import { fillIn } from "../motion.ts";
import {
	type DraftPreview,
	fetchPreview,
	type OpenGraphMetadata,
	type PreviewFailure,
	previewFailure,
	previewHost,
	previewImageUrl,
	previewSelection,
} from "../link_preview.ts";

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

/** Asks the controller to load a preview after a short delay. The controller
 * owns the request, so unmounting only clears the timer. */
function PreviewEffect({ service, draft, id }: { service: string; draft: DraftKey; id: number }) {
	const browser = useRoomsBrowser();
	useEffect(() => {
		const timer = setTimeout(() => browser.loadPreview(draft, id, service), FETCH_SETTLE_MS);
		return () => clearTimeout(timer);
	}, [browser, service, draft, id]);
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
	const browser = useRoomsBrowser();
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
			onClick={() => browser.removePreview(draft, preview.id)}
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
					<strong>{preview.failure.summary}</strong>
					{preview.failure.action && <span>{preview.failure.action}</span>}
				</div>
				{preview.failure.retry !== "never" && (
					<Button
						variant="quiet"
						className="link-preview-retry"
						onClick={() => browser.retryPreview(draft, preview.id)}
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

type ReadState =
	| { state: "loading"; attempt: number }
	| { state: "ready"; attempt: number; metadata: OpenGraphMetadata }
	| { state: "failed"; attempt: number; failure: PreviewFailure };

function MessagePreview({ service, url }: { service: string; url: string }) {
	const [read, setRead] = useState<ReadState>({ state: "loading", attempt: 0 });
	useEffect(() => {
		if (read.state !== "loading") return;
		const attempt = read.attempt;
		const abort = new AbortController();
		void fetchPreview(service, url, abort.signal).then(
			(metadata) =>
				setRead((current) =>
					current.state === "loading" && current.attempt === attempt
						? { state: "ready", attempt, metadata }
						: current
				),
			(error) => {
				if (abort.signal.aborted) return;
				setRead((current) =>
					current.state === "loading" && current.attempt === attempt
						? { state: "failed", attempt, failure: previewFailure(error) }
						: current
				);
			},
		);
		return () => abort.abort();
	}, [read, service, url]);
	const arriving = useFilledIn<HTMLElement>(read.state, .65);
	if (read.state === "loading") {
		return (
			<article className="link-preview-card loading" ref={arriving} data-arrival="fade">
				<span>{linkPreviewLoading}</span>
			</article>
		);
	}
	if (read.state === "failed") {
		// The authored link remains the useful fallback. A reader-side preview
		// refusal should not turn a delivered message into an error panel.
		return null;
	}
	return (
		<article className="link-preview-card ready" ref={arriving} data-arrival="fade">
			<PreviewLink service={service} url={url} metadata={read.metadata} />
		</article>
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
