// The kitchen sink's chapter on live objects: the line view and the opened
// view's body, drawn from fixed values with no session behind them.

import { type ReactNode, useId } from "react";
import { ENDING_WORDS, FOLLOW_STOPS, PROGRESS_CLOSED_WORD, PROGRESS_OPEN_WORDS } from "../../lib/application_data.ts";
import { RoomsError } from "../../lib/error_codes.ts";
import { LIVE_CONTROL_REFUSED, SESSION_UNREACHABLE } from "../../lib/failure_data.ts";
import { failureSaid } from "../../lib/text/failure.ts";
import * as terminalSamples from "../../lib/live/terminal_sample.ts";
import type { TranscriptHead } from "../../lib/live/transcript.ts";
import {
	kitchenLiveBot,
	kitchenLiveCommand,
	kitchenLiveCommandEnded,
	kitchenLiveCommandNote,
	kitchenLiveCommandOpened,
	kitchenLiveCommandOpenedNote,
	kitchenLiveCommandOutline,
	kitchenLiveCommandRunning,
	kitchenLiveCounted,
	kitchenLiveLine,
	kitchenLiveLineNote,
	kitchenLiveMine,
	kitchenLiveOpened,
	kitchenLiveOpenedNote,
	kitchenLiveOwnWords,
	kitchenLiveProse,
	kitchenLiveRefusal,
	kitchenLiveRequest,
	kitchenLiveRoom,
	kitchenLiveSaid,
	kitchenLiveSession,
	kitchenLiveStates,
	kitchenLiveStep,
	kitchenLiveStopCause,
	kitchenLiveTheirs,
	kitchenLiveUnreachable,
	kitchenLiveWaitsOnYou,
	kitchenLiveWhole,
} from "../../lib/text/kitchen.ts";
import { liveProgressWords, liveThreadStatusWords } from "../../lib/text/live.ts";
import { invariant } from "../../lib/invariant.ts";
import { Row, Sample } from "./KitchenSample.tsx";
import { ModalCard } from "./ModalCard.tsx";
import { ModalHead } from "./ModalHead.tsx";
import { type Frame, frameOf } from "./live/frame.ts";
import type { LiveCall, LiveKind, LiveUnder } from "./live/kind.ts";
// The kinds as the opened view draws them, which hold the line's own drawing.
import { terminalOpened as terminal } from "./live/terminal/opened.ts";
import { transcriptOpened as kind } from "./live/transcript/opened.ts";
import { LiveLinesBox } from "./live/LiveLinesBox.tsx";
import { LiveLineView } from "./live/LiveLineView.tsx";
import { KindMark, openedClass } from "./live/OpenedCard.tsx";
import { LiveOpenedView, openedHead } from "./live/LiveOpenedView.tsx";
import { LineRow } from "./panes/LineRow.tsx";
import { RichText } from "./panes/RichText.tsx";
import { briefSample, following, standing, stopped, wholeSample, withProse } from "./live/sample.ts";
import { SessionChipView, type SessionStanding } from "./live/SessionStanding.tsx";
import { readTerminal } from "./live/terminal/drawing.ts";
import { terminalStatusText } from "./live/terminal/status.ts";
import { progressText } from "./live/transcript/progress.ts";
import type { Followed } from "./session/managed/following.ts";

/** How a generated terminal state stands, in the card's own words. */
function standsAs(state: string): string {
	const drawing = readTerminal(state);
	invariant(drawing != null, "a generated terminal sample reads back");
	return terminalStatusText(drawing.status);
}
/** A terminal state the kind generated, as a store holds it while it is followed. */
function command(state: string): Followed {
	return { phase: "following", copy: { revision: "1", state }, calls: true };
}
const noop = () => {};
/** A control that takes a moment and then settles, as a reachable one does. */
const settles: LiveCall = () => new Promise((settle) => setTimeout(() => settle(""), 1200));
const refuses: LiveCall = () => Promise.reject(new RoomsError(LIVE_CONTROL_REFUSED, kitchenLiveStopCause));

function Line(
	{ followed, hasText = true, call = settles, of = kind }: {
		followed: Followed | null;
		hasText?: boolean;
		call?: LiveCall;
		of?: LiveKind;
	},
) {
	const words = useId();
	return (
		<div className="live-line">
			<LiveLineView
				frame={frameOf(of, followed, call)}
				words={words}
				hasText={hasText}
				onOpen={noop}
				onRetry={noop}
			/>
		</div>
	);
}

/** A line as a member says it, with the object under its words, in the log's own row. */
function Bubble({ mine, said, children }: { mine: boolean; said: string | null; children: ReactNode }) {
	return (
		<LineRow mine={mine} who={null}>
			<div className="bubble">
				{said != null && <RichText text={said} nick="" />}
				<LiveLinesBox hasText={said != null}>{children}</LiveLinesBox>
			</div>
		</LineRow>
	);
}

/** Each way a transcript stands, from the kind's own words. */
const progress: readonly TranscriptHead["progress"][] = [
	...PROGRESS_OPEN_WORDS,
	...ENDING_WORDS.map((ending) => ({ [PROGRESS_CLOSED_WORD]: ending })),
];
const states: readonly (readonly [string, Followed])[] = [
	[kitchenLiveStates.asking, { phase: "asking" }],
	// Each way a follow stops with a copy kept, by the word its session says.
	...FOLLOW_STOPS.map((word) => [word, stopped(briefSample, word)] as const),
	[kitchenLiveStates.bare, stopped(null, "unreachable")],
	[kitchenLiveStates.refused, { phase: "refused", reason: kitchenLiveRefusal }],
	[kitchenLiveStates.unreadable, { phase: "following", copy: { revision: "1", state: "{" }, calls: false }],
];
function Column({ label, children }: { label: string; children: ReactNode }) {
	return (
		<div className="kitchen-live-column">
			<p className="kitchen-note">{label}</p>
			{children}
		</div>
	);
}

/** The opened view's card as `LiveOpened` draws it, standing in the page rather than over it. */
function Opened({ label, kind, frame }: { label: string; kind: LiveKind; frame: Frame }) {
	const { title, settings } = openedHead(frame);
	const compact = frame.form !== "reading";
	return (
		<Column label={label}>
			<ModalCard fixedHeight={!compact} className={`${openedClass(kind, compact)} kitchen-live-card`}>
				<div className="modal-body">
					<ModalHead
						mark={<KindMark kind={kind} />}
						title={title}
						actions={settings}
						onClose={noop}
					/>
					<LiveOpenedView frame={frame} onRetry={noop} />
				</div>
			</ModalCard>
		</Column>
	);
}

/** A session standing `progress`, at work on or waiting for `said`, a third of the way through its context. */
function session(progress: SessionStanding["progress"], said: string | null, asks = false): SessionStanding {
	return { progress, said, asks, context: { used: 61_400, size: 200_000 } };
}
const sessions: readonly (readonly [string, SessionStanding])[] = [
	[liveThreadStatusWords.open, session(null, null)],
	[liveProgressWords.working, session("working", kitchenLiveStep)],
	[kitchenLiveWaitsOnYou, session("waiting", kitchenLiveRequest, true)],
	[liveProgressWords.waiting, session("waiting", kitchenLiveRequest)],
];

/** Beneath the sample record, a command that still runs. */
const beneath: LiveUnder = {
	draws: () => true,
	useStanding: () => frameOf(terminal, command(terminalSamples.TERMINAL_RUNNING_BRIEF), settles),
	open: noop,
};

export function KitchenLive() {
	const whole = frameOf(kind, following(wholeSample), settles, beneath);
	const brief = frameOf(kind, following(briefSample), refuses);
	const unreachable: Frame = { form: "note", note: failureSaid(SESSION_UNREACHABLE), retry: true };
	return (
		<>
			<Sample label={kitchenLiveLine} note={kitchenLiveLineNote}>
				<Row>
					{[kitchenLiveMine, kitchenLiveTheirs].map((label) => (
						<Column key={label} label={label}>
							<Bubble mine={label === kitchenLiveMine} said={kitchenLiveSaid}>
								<Line followed={following(briefSample, "1", label === kitchenLiveMine)} />
							</Bubble>
						</Column>
					))}
				</Row>
				<Row>
					<Column label={kitchenLiveOwnWords}>
						<Bubble mine={false} said={null}>
							<Line followed={following(withProse(briefSample, kitchenLiveProse))} hasText={false} />
						</Bubble>
					</Column>
				</Row>
				<Row>
					{progress.map((stands) => (
						<Column key={progressText(stands)} label={progressText(stands)}>
							<Line followed={following(standing(briefSample, stands))} />
						</Column>
					))}
				</Row>
				<Row>
					{states.map(([label, followed]) => (
						<Column key={label} label={label}>
							{/* An object that is gone speaks only in a line with no words of its own. */}
							<Line
								followed={followed}
								hasText={!(followed.phase === "stopped" && followed.stopped === "gone")}
							/>
						</Column>
					))}
				</Row>
			</Sample>
			<Sample label={kitchenLiveOpened} note={kitchenLiveOpenedNote}>
				<Row>
					<Opened label={kitchenLiveWhole} kind={kind} frame={whole} />
					<Opened label={kitchenLiveCounted} kind={kind} frame={brief} />
					<Opened label={kitchenLiveUnreachable} kind={kind} frame={unreachable} />
				</Row>
			</Sample>
			<Sample label={kitchenLiveSession}>
				<Row>
					{sessions.map(([label, standing]) => (
						<Column key={label} label={label}>
							<SessionChipView
								poster={kitchenLiveBot}
								room={kitchenLiveRoom}
								standing={standing}
								mobile={false}
								onOpen={noop}
							/>
						</Column>
					))}
				</Row>
			</Sample>
			<Sample label={kitchenLiveCommand} note={kitchenLiveCommandNote}>
				<Row>
					<Column label={kitchenLiveTheirs}>
						<Bubble mine={false} said={null}>
							<Line
								of={terminal}
								followed={command(terminalSamples.TERMINAL_RUNNING_BRIEF)}
								hasText={false}
							/>
						</Bubble>
					</Column>
				</Row>
				<Row>
					{[
						terminalSamples.TERMINAL_EXITED_BRIEF,
						terminalSamples.TERMINAL_FAILED_BRIEF,
						terminalSamples.TERMINAL_STOPPED_BRIEF,
						terminalSamples.TERMINAL_LOST_BRIEF,
					].map((state) => (
						<Column key={state} label={standsAs(state)}>
							<Line of={terminal} followed={command(state)} />
						</Column>
					))}
				</Row>
			</Sample>
			<Sample label={kitchenLiveCommandOpened} note={kitchenLiveCommandOpenedNote}>
				<Row>
					<Opened
						label={kitchenLiveCommandRunning}
						kind={terminal}
						frame={frameOf(terminal, command(terminalSamples.TERMINAL_RUNNING_WHOLE), settles)}
					/>
					<Opened
						label={kitchenLiveCommandEnded}
						kind={terminal}
						frame={frameOf(terminal, command(terminalSamples.TERMINAL_FAILED_WHOLE), settles)}
					/>
					<Opened
						label={kitchenLiveCommandOutline}
						kind={terminal}
						frame={frameOf(terminal, command(terminalSamples.TERMINAL_OUTLINE_WHOLE), settles)}
					/>
				</Row>
			</Sample>
		</>
	);
}
