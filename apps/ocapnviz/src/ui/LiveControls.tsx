/** Record starts a fresh capture. Only Stop replaces the loaded document,
 * so ask before recording and keep Discard available during the capture. */

import { type ConfirmRequest, requestConfirm } from "./confirm.ts";
import { c } from "./tokens.ts";

const RECORD_CONFIRM: ConfirmRequest = {
	title: "Replace this document when recording stops?",
	detail: "Stop replaces the current document with the recording. " +
		"Discard keeps the document and its unsaved changes.",
	confirmLabel: "Record",
};

export function LiveControls({
	recording,
	disabled,
	bufferHasContent,
	onStart,
	onStop,
	onDiscard,
}: {
	recording: boolean;
	disabled: boolean;
	/** Drives the discard-warning gate on Record. True iff the
	 * buffer has any events (fixture loaded, file opened, prior
	 * recording present). */
	bufferHasContent: boolean;
	onStart: () => void;
	/** Claim the recording and land in Play. */
	onStop: () => void;
	/** Throw the recording away, staying in Live. */
	onDiscard: () => void;
}) {
	if (recording) {
		return (
			<>
				<button
					type="button"
					className="ocv-btn is-active ocv-arrive"
					onClick={onStop}
					title="Stop and review the recording in Play"
					aria-label="Stop recording"
				>
					<span style={dotStyle} />
					<span key="stop" className="ocv-copy-reveal">Stop</span>
				</button>
				<button
					type="button"
					className="ocv-btn is-ghost ocv-arrive"
					onClick={onDiscard}
					title="Discard the recording"
					aria-label="Discard recording"
				>
					Discard
				</button>
			</>
		);
	}
	return (
		<button
			type="button"
			className="ocv-btn ocv-arrive"
			onClick={async () => {
				if (
					bufferHasContent && !await requestConfirm(RECORD_CONFIRM)
				) return;
				onStart();
			}}
			disabled={disabled}
			title="Start recording from now"
			aria-label="Start recording"
		>
			<span style={dotStyle} />
			<span key="record" className="ocv-copy-reveal">Record</span>
		</button>
	);
}

const dotStyle: React.CSSProperties = {
	width: 8,
	height: 8,
	borderRadius: "50%",
	background: c.danger,
	display: "inline-block",
	// No margin: `.ocv-btn` already gaps its own children, and a margin
	// on top of that gap put the dot twice as far from its label as
	// every other button's glyph.
};
