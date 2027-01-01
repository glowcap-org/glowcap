// What the viewer draws a posted file on, loaded with the first file opened.
// A picture has a stage of its own (`ViewerImage.tsx`). Every other file is
// drawn here: a video, or why there is nothing to see yet.
import type { MouseEventHandler } from "react";
import type { AttachmentView } from "../../state/chat/conversation.ts";
import type { presentedKind } from "../../state/chat/media.ts";
import { CopyError } from "../../controls/Copy.tsx";
import { IconButton } from "../../controls/IconButton.tsx";
import { fillIn } from "../../behavior/motion.ts";
import { viewerNotDrawn, viewerPreviewDeferred, viewerTryAgain } from "../../../../lib/text/page.ts";
import { viewerLoading } from "../../../../lib/text/controls.ts";

export { ViewerImage } from "./ViewerImage.tsx";

export function ViewerFile({ file, kind, onBackdrop, onOpen, onDeferred }: {
	file: AttachmentView;
	kind: ReturnType<typeof presentedKind>;
	onBackdrop: MouseEventHandler;
	/** Ask for the file again. */
	onOpen(): void;
	/** The preview is asked for from a button that then goes. */
	onDeferred(): void;
}) {
	return (
		<div
			className="viewer-stage"
			onClick={onBackdrop}
		>
			{file.url === undefined || file.preview === "pending"
				? file.error === undefined
					? <span className="viewer-wait" aria-label={viewerLoading} />
					: (
						<span className="viewer-failure" data-arrival="fade" role="alert">
							{file.error}
							<span className="actions">
								<CopyError text={file.error} tone="inverse" size="normal" />
								{file.lost !== true && (
									<IconButton
										icon="retry"
										label={viewerTryAgain(file.name)}
										variant="ghost"
										tone="inverse"
										onClick={onOpen}
									/>
								)}
							</span>
						</span>
					)
				: file.preview === "deferred"
				? (
					<span className="viewer-failure" data-arrival="fade">
						{viewerPreviewDeferred}
						<IconButton
							icon="retry"
							label={viewerTryAgain(file.name)}
							variant="ghost"
							tone="inverse"
							onClick={() => {
								onDeferred();
								onOpen();
							}}
						/>
					</span>
				)
				: kind === "video"
				? (
					<video
						src={file.url}
						controls
						autoPlay
						playsInline
						onLoadedData={(event) => fillIn(event.currentTarget, .45)}
					/>
				)
				: (
					<span className="viewer-failure" data-arrival="fade" role="alert">
						{viewerNotDrawn}
						<CopyError text={viewerNotDrawn} tone="inverse" size="normal" />
					</span>
				)}
		</div>
	);
}
