// A posted file at full size, over the whole interface.
//
// It sits beside Settings rather than inside a message, for the same reason
// Settings does: an overlay that covers the page is not part of the thing that
// opened it. Both use the native-dialog lifecycle in `modal.ts`.
// The store names the line being viewed rather than copying the file out of
// it, so bytes arriving while the viewer is open reach it.
//
// There is no card here. Settings is a panel because it is a form with fields
// and a title. A picture is the content, and a frame around it would only take
// space from it. What the viewer adds is a bar with the file's name and the
// two things there are to do (save it, or leave) over a legibility gradient
// rather than a surface, because the media behind it can be any colour. A
// picture has two sizes, fitted and actual, and the stage scrolls the second
// natively; `ViewerImage` says why there is no third. The stage loads with the
// first file opened.

import { type CSSProperties, memo, type MouseEvent, useCallback, useRef, useState } from "react";
import { useAppActs } from "../../state/app_acts.ts";
import { useSessionActs } from "../../session/acts.ts";
import { IconButton } from "../../controls/IconButton.tsx";
import { useRoomsState } from "../../state/use_state.ts";
import { viewedAttachment } from "../../state/all.ts";
import { kindOf, pictureOf, presentedKind } from "../../state/chat/media.ts";
import { saveAs } from "../../content/download.ts";
import { useHeldModal, useLast, useModalDialog } from "../../behavior/modal.ts";
import { LatePart } from "../../controls/Loading.tsx";
import { arriving, kept } from "../../behavior/lazy.ts";
import { still } from "../../behavior/motion.ts";
import { fileDownload, viewerActualSize, viewerFit } from "../../../../lib/text/page.ts";
import { modalClose, viewerLoading } from "../../../../lib/text/controls.ts";

const loadStage = kept(() => import("./ViewerStage.tsx"));

const ViewerImage = arriving(loadStage, (module) => module.ViewerImage);
const ViewerFile = arriving(loadStage, (module) => module.ViewerFile);

export const Viewer = memo(function Viewer() {
	const viewing = useRoomsState((state) => state.viewing);
	const file = useRoomsState((state) => viewedAttachment(state));
	const open = viewing !== null && file !== null;
	const convKey = viewing?.key ?? "";
	const app = useAppActs();
	const acts = useSessionActs();
	const dialog = useRef<HTMLDialogElement>(null);
	const closeButton = useRef<HTMLButtonElement>(null);
	const downloadButton = useRef<HTMLButtonElement>(null);
	const shown = useLast(file);
	const kind = shown != null ? presentedKind(shown) : "file";
	const canStep = shown != null && kindOf(shown.mime) === "image";
	const picture = shown != null && kind === "image" ? pictureOf(shown) : undefined;
	const { held, onExited } = useHeldModal(open);
	useModalDialog(dialog, () => app.closeViewer(), closeButton, open, onExited);
	// Fitted or actual size, and whether actual size would show anything more.
	// Held here rather than in the stage because the bar's zoom button is the
	// same state with a different handle.
	const [actual, setActual] = useState(false);
	const image = useRef<HTMLImageElement>(null);
	const zoomFrom = useRef<{ src: string; rect: DOMRect } | null>(null);
	const clearZoom = useCallback(() => {
		zoomFrom.current = null;
	}, []);
	const toggleZoom = () => {
		zoomFrom.current = picture == null || image.current == null || still()
			? null
			: { src: picture, rect: image.current.getBoundingClientRect() };
		setActual((zoomed) => !zoomed);
	};
	const [oversized, setOversized] = useState(false);
	// What the stage's own scrollbar takes out of the window's width, so the
	// bar can stop short of it. See `.viewer-bar` for why it cannot simply
	// stop taking the pointer there.
	const [gutter, setGutter] = useState(0);
	const [shownId, setShownId] = useState(shown?.id);
	// Reset before rendering the new stage. A passive effect can overwrite
	// the new image's load/layout measurement after it has already arrived.
	if (shownId !== shown?.id) {
		setShownId(shown?.id);
		setActual(false);
		setOversized(false);
		setGutter(0);
	}
	if (!held || shown == null) return null;
	const backdrop = (event: MouseEvent) => {
		if (event.target === event.currentTarget) app.closeViewer();
	};

	return (
		<dialog
			ref={dialog}
			className="viewer"
			style={{ "--viewer-gutter": `${gutter}px` } as CSSProperties}
			aria-label={shown.name}
			aria-keyshortcuts={canStep ? "ArrowLeft ArrowRight" : undefined}
			onKeyDown={(event) => {
				if (
					!canStep || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey ||
					(event.key !== "ArrowLeft" && event.key !== "ArrowRight")
				) return;
				event.preventDefault();
				acts.stepViewer(event.key === "ArrowLeft" ? "previous" : "next");
			}}
		>
			<div className="viewer-bar">
				<span className="name" title={shown.name}>{shown.name}</span>
				{picture !== undefined && (
					<IconButton
						id="viewerZoom"
						data-arrival="rise"
						icon={actual ? "collapse" : "expand"}
						label={actual ? viewerFit(shown.name) : viewerActualSize(shown.name)}
						variant="ghost"
						tone="inverse"
						disabled={!oversized && !actual}
						onClick={toggleZoom}
					/>
				)}
				{shown.url !== undefined && (
					<IconButton
						ref={downloadButton}
						data-arrival="rise"
						icon="download"
						label={fileDownload(shown.name)}
						variant="ghost"
						tone="inverse"
						onClick={() => saveAs(shown.url!, shown.name)}
					/>
				)}
				<IconButton
					ref={closeButton}
					icon="close"
					label={modalClose}
					variant="ghost"
					tone="inverse"
					onClick={() => app.closeViewer()}
				/>
			</div>
			<LatePart
				what={shown.name}
				over={String(shown.id)}
				wait={
					<div className="viewer-stage" onClick={backdrop}>
						<span className="viewer-wait" aria-label={viewerLoading} />
					</div>
				}
				broke={(card) => <div className="viewer-stage" onClick={backdrop}>{card}</div>}
			>
				{picture !== undefined
					? (
						<ViewerImage
							src={picture}
							alt={shown.name}
							dimensions={shown.picture}
							actual={actual}
							oversized={oversized}
							onMeasure={setOversized}
							onGutter={setGutter}
							image={image}
							zoomFrom={zoomFrom}
							clearZoom={clearZoom}
							onToggle={toggleZoom}
							onBackdrop={() => app.closeViewer()}
						/>
					)
					: (
						<ViewerFile
							file={shown}
							kind={kind}
							onBackdrop={backdrop}
							onOpen={() => acts.openFile(convKey, shown.id)}
							onDeferred={() => downloadButton.current?.focus()}
						/>
					)}
			</LatePart>
		</dialog>
	);
});
