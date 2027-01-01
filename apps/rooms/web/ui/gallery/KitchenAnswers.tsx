// The kitchen sink's second half: what the window says back. A page notice
// that leaves on its own, a reply that stays beside its control, a failure on
// the thing itself, an answer in the log, a wait where the thing will stand,
// and the four words for a connection.

import { Button } from "../controls/Button.tsx";
import {
	kitchenBesideControl,
	kitchenInTheLog,
	kitchenOnThing,
	kitchenPageNotice,
	kitchenRetryPicture,
	kitchenTryPictureAgain,
} from "../../../lib/text/kitchen.ts";
import { messageRetry, viewerLoading } from "../../../lib/text/controls.ts";
import { notifyOnMention } from "../../../lib/text/settings.ts";
import { linkPreviewLoading } from "../../../lib/text/link_preview.ts";
import { CrashCard } from "../controls/ErrorBoundary.tsx";
import { Field } from "../controls/Field.tsx";
import { Icon } from "../controls/icons.tsx";
import { CopyError } from "../controls/Copy.tsx";
import { IconButton } from "../controls/IconButton.tsx";
import { LoadingLine } from "../controls/Loading.tsx";
import { useAppActs } from "../state/app_acts.ts";
import { Refusal } from "../controls/Refusal.tsx";
import { Said } from "../controls/Said.tsx";
import { PHASE_SAID } from "../content/text.ts";
import { ToastCard } from "../controls/Toast.tsx";
import type { SessionPhase } from "../state/rooms/directory.ts";
import { Row, Sample } from "./KitchenSample.tsx";
import { useState } from "react";
import { Input } from "../controls/Input.tsx";

const phases: readonly SessionPhase[] = [
	"connected",
	"connecting",
	"reconnecting",
	"disconnected",
];

/** A refusal that names a whole locator, too long for a notice or a field's line. */
const LONG_REFUSAL = "Could not reach ocapn://abcdefghijklmnopqrstuvwxyz0123456789.onion/s/" +
	"unreachableswissnum: the peer closed the session before the handshake finished.";

const PEER_CLOSED = "The peer closed before those bytes arrived.";

const NOTICES = [
	["success", "Success"],
	["failure", "Failure"],
	["warning", "Warning"],
] as const;
const noticeSaid = (kind: string) => `A ${kind} notice`;

export function KitchenAnswers() {
	const app = useAppActs();
	const [dynamicRefusal, setDynamicRefusal] = useState("");
	return (
		<>
			<Sample
				label={kitchenPageNotice}
				note="A refusal with nowhere on the control to live. It leaves on its own. Press to see one live, above this card."
			>
				<div className="kitchen-toasts">
					{NOTICES.map(([kind]) => (
						<ToastCard
							key={kind}
							kind={kind}
							text={noticeSaid(kind)}
							onDismiss={() => undefined}
						/>
					))}
					<ToastCard kind="failure" text={LONG_REFUSAL} onDismiss={() => undefined} />
				</div>
				<Row>
					{NOTICES.map(([kind, name]) => (
						<Button
							key={kind}
							variant="quiet"
							onClick={() => app.toast(kind, noticeSaid(kind))}
						>
							{name}
						</Button>
					))}
				</Row>
			</Sample>
			<Sample
				label={kitchenBesideControl}
				note="Danger marks a refusal. Warning marks a standing condition the reader can fix. A long reason stays two lines here. More opens the rest."
			>
				<div className="kitchen-stack">
					<p className="kitchen-note">A field that would not take the value</p>
					<Field
						id="kitchenInvalid"
						label="Display name"
						said="That name is too long for this room (32 characters)."
					>
						{({ id, describedBy, invalid }) => (
							<Input
								id={id}
								readOnly
								value="a name that will not fit"
								aria-invalid={invalid}
								aria-describedby={describedBy}
							/>
						)}
					</Field>
				</div>
				<div className="kitchen-stack">
					<p className="kitchen-note">A reason too long to keep beside the field</p>
					<Field
						id="kitchenLong"
						label="Locator"
						said={LONG_REFUSAL}
					>
						{({ id, describedBy, invalid }) => (
							<Input
								id={id}
								readOnly
								value="ocapn://…"
								aria-invalid={invalid}
								aria-describedby={describedBy}
							/>
						)}
					</Field>
				</div>
				<div className="kitchen-stack">
					<p className="kitchen-note">A standing condition on a control that stays</p>
					<Row>
						<IconButton icon="bell" label={notifyOnMention} aria-pressed="true" />
					</Row>
					<Said kind="warning">
						Notifications are on here, but this browser is blocking them.
					</Said>
				</div>
				<div className="kitchen-stack">
					<p className="kitchen-note">A failure that brings its own way forward</p>
					<Refusal
						kind="warning"
						said="This server wants you to sign in."
						next="Sign in on its own page, then come back and try again."
					>
						<Button variant="quiet">Try again</Button>
					</Refusal>
				</div>
				<div className="kitchen-stack">
					<p className="kitchen-note">A refusal that arrives after the action</p>
					<Row>
						<Button
							id="kitchenDynamicRefusalRun"
							variant="quiet"
							onClick={() =>
								setDynamicRefusal(
									"Could not reach ocapn://dynamic.example/s/unreachableswissnum: " +
										"the peer closed the session before the asynchronous request finished, " +
										"so none of the queued capability work was accepted and the operation remains pending " +
										"until a reachable route can be established.",
								)}
						>
							Run request
						</Button>
					</Row>
					<Said id="kitchenDynamicRefusal" kind="failure">{dynamicRefusal}</Said>
				</div>
				<div className="kitchen-stack">
					<p className="kitchen-note">The draft is past what this room will carry</p>
					<div className="hint room-cap over">12 bytes too long for this room</div>
				</div>
			</Sample>
			<Sample
				label={kitchenOnThing}
				note="The message, the file, or the pane that failed. Retry sits on it. A render that threw replaces only that pane."
			>
				<div className="kitchen-log">
					<div className="row mine">
						<div className="stack">
							<div className="bubble failed">
								hello
								<div className="delivery-failure" role="status">
									<span>Not sent</span>
									<span>The room is closed.</span>
									<CopyError text="The room is closed." tone="on-accent" />
									<IconButton
										icon="retry"
										label={messageRetry}
										size="small"
										variant="ghost"
										tone="on-accent"
									/>
								</div>
							</div>
						</div>
					</div>
				</div>
				<div className="attach attach-media pending kitchen-tile" style={{ aspectRatio: "4 / 3" }}>
					<button type="button" className="act" aria-label={kitchenRetryPicture}>
						<Icon name="retry" />
						<span>Retry</span>
					</button>
					<span className="why" role="alert">{PEER_CLOSED}</span>
				</div>
				<div className="kitchen-viewer">
					<span className="viewer-failure" role="alert">
						{PEER_CLOSED}
						<span className="actions">
							<CopyError
								text={PEER_CLOSED}
								tone="inverse"
								size="normal"
							/>
							<IconButton
								icon="retry"
								label={kitchenTryPictureAgain}
								variant="ghost"
								tone="inverse"
							/>
						</span>
					</span>
				</div>
				<CrashCard
					part="message log"
					message="Something in this part of the page went wrong."
					onRetry={() => undefined}
				/>
			</Sample>
			<Sample
				label={kitchenInTheLog}
				note="A conversation-local answer: a send that never left, a command this tab ran. Shared joins stay a centered pill. This tab's own answers sit in the dashed well."
			>
				<div className="kitchen-log">
					<div className="sys here">
						<div className="sys-aside">
							<span className="aside-mark" aria-hidden="true">Only you</span>
							<div className="sys-run">
								<span className="sys-line">
									{PHASE_SAID.disconnected + ". Your message was not sent."}
								</span>
							</div>
						</div>
					</div>
				</div>
			</Sample>
			<Sample
				label="Waiting"
				note="Light crosses the lines where words will stand. A ring turns where a picture will."
			>
				<div className="link-preview-list message-link-previews">
					<article className="link-preview-card loading">
						<LoadingLine said={linkPreviewLoading} />
					</article>
				</div>
				<div className="kitchen-viewer">
					<span className="viewer-wait" aria-label={viewerLoading} />
				</div>
			</Sample>
			<Sample
				label="Connection"
				note="The sidebar and the directory card share these four. Color and shape carry the phase, and the words say it for everyone else."
			>
				<Row>
					{phases.map((phase) => (
						<span key={phase} className="kitchen-person">
							<span className={"dot " + phase} aria-hidden="true" />
							{PHASE_SAID[phase]}
						</span>
					))}
				</Row>
			</Sample>
		</>
	);
}
