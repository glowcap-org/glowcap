// An agent's session, drawn in the parts its views share: the name a reader
// knows it by, which is the bot and the room it talks in, how full its
// context is, and how it stands at its own view's foot. How it stands is how
// its newest turn stands while that turn works or waits, and an open session
// with no turn at work is ready, which its foot says with no mark. A turn that
// waits on this reader is answered in its own record, so the foot that says
// so opens that record. While the foot stands as the newest turn does, that
// turn's card in the session's lines tells a reader of each change, so the
// foot's words are quiet, and they speak once the session itself ended or
// lost contact.
import type { Frame } from "../frame.ts";
import type { ReactNode } from "react";
import type { Thread, ThreadContext } from "../../../../lib/live/thread.ts";
import { QUESTION } from "../../../../lib/live/transcript.ts";
import {
	liveContextMeasures,
	liveContextUsed,
	liveProgressWords,
	liveSessionTitle,
	liveThreadStatusWords,
} from "../../../../lib/text/live.ts";
import { liveAnswerOpen } from "../../../../lib/text/live_opened.ts";
import { Button } from "../../controls/Button.tsx";
import { useConversationPosting } from "../posting.ts";
import { Icon } from "../../controls/icons.tsx";
import type { Opened } from "../../session/following.ts";
import type { LiveDrawn, LiveUnder } from "../kind.ts";
import { LiveChipFace } from "../LiveChip.tsx";
import { LiveStatus } from "../LiveStatus.tsx";
import type { ProgressWord } from "../Marks.tsx";
import { useLivePlace } from "../place.ts";
import { contextFigure, contextPercent } from "./context.ts";
import { useTurnRequest, waitingNotice, waitingSaid, waitsOnReader } from "../transcript/waiting.ts";

export const THREAD_PROGRESS: Readonly<Record<Thread["status"], ProgressWord>> = {
	open: "idle",
	closed: "done",
	lost: "lost",
	reset: "lost",
};

/** The session's name where its line stands, or its harness outside one. */
function useSessionName(thread: Thread): string {
	const place = useLivePlace();
	return place == null ? thread.harness : liveSessionTitle(place.poster, place.room);
}

export function ThreadTitle({ value }: LiveDrawn<Thread>) {
	return useSessionName(value);
}

/** The session as a turn's dialog shows it under its title: its name and how
 * full its context is. The chip is named by these words, so it says the
 * figure in full, and how the session stands once it is no longer ready. */
export function ThreadChip({ value }: LiveDrawn<Thread>) {
	const name = useSessionName(value);
	const figure = contextFigure(value.context);
	const percent = value.context == null ? null : contextPercent(value.context);
	const spoken = [
		...(percent == null ? [] : [liveContextUsed(percent)]),
		...(value.status === "open" ? [] : [liveThreadStatusWords[value.status]]),
	];
	return (
		<LiveChipFace
			mark={<Icon name="session" size={14} />}
			name={name}
			unseen={spoken.length > 0 ? `, ${spoken.join(", ")}` : null}
			figure={figure?.figure ?? null}
			figureTitle={figure?.title}
		/>
	);
}

/** How full the context is, among the foot's words, or nothing before the
 * agent says. The words after the figure say what it measures, and a phone
 * shows the figure alone, as a chip does, while a screen reader still reads
 * them (`live-thread.css`). */
function ContextUse({ context }: { context: ThreadContext | null }) {
	const figure = contextFigure(context);
	if (figure == null) return null;
	return (
		<span className="live-context" title={figure.title}>
			{figure.figure}
			<span className="live-context-words">{liveContextMeasures}</span>
		</span>
	);
}

/** How the session stands and how full its context is. The title already
 * names whose session it is, so these words do not. An open session stands
 * as its newest turn does while that turn works or waits. */
export function ThreadStatus({ value, under }: LiveDrawn<Thread>) {
	const newest = value.turns.at(-1);
	if (under != null && newest != null && value.status === "open") {
		return (
			<NewestStatus
				value={value}
				newest={{ number: newest.transcript.reference, kind: newest.transcript.kind }}
				under={under}
			/>
		);
	}
	return (
		<SessionStatus
			value={value}
			progress={value.status === "open" ? null : THREAD_PROGRESS[value.status]}
			said={liveThreadStatusWords[value.status]}
		/>
	);
}

type Newest = { value: Thread; newest: Opened; under: LiveUnder };
function NewestStatus(props: Newest) {
	return props.under.drawStanding(props.newest, (standing) => <TurnStatus {...props} standing={standing} />);
}
function TurnStatus({ value, newest, under, standing }: Newest & { standing: Frame | null }) {
	const progress = standing?.form === "reading" ? standing.reading.progress : null;
	// The newest turn's brief copy names the step it waits on, and the session
	// names who asked it.
	const step = standing?.form === "reading" ? standing.reading.now : null;
	const place = useLivePlace();
	const canPost = useConversationPosting(place?.conv);
	const at = place?.conv == null || canPost ? place : null;
	const request = useTurnRequest(progress === "waiting" ? under.parent ?? null : null, newest);
	const turn = value.turns.at(-1);
	const fallback = step?.label === QUESTION || step?.label === "approval"
		? {
			question: step?.label === QUESTION,
			control: false,
			askers: turn?.askers ?? [],
			roomAskers: turn?.asks.flatMap((line) => line.author == null ? [] : [line.author]),
		}
		: null;
	const waits = request ?? fallback;
	if (progress === "waiting") {
		const answer = waitsOnReader(waits, at) && (
			<Button
				variant="link"
				className="live-answer"
				aria-haspopup="dialog"
				onClick={(event) => under.open(newest, event.currentTarget, turn ?? null, value.control == null)}
			>
				{liveAnswerOpen}
			</Button>
		);
		return (
			<SessionStatus
				value={value}
				progress={progress}
				said={waitingSaid(waits, at, waitingNotice(step))}
				opens={answer}
				spoken={false}
			/>
		);
	}
	if (progress === "working") {
		return <SessionStatus value={value} progress={progress} said={liveProgressWords[progress]} spoken={false} />;
	}
	return <SessionStatus value={value} progress={null} said={liveThreadStatusWords.open} spoken={false} />;
}

function SessionStatus(
	{ value, progress, said, opens = null, spoken = true }: {
		value: Thread;
		progress: ProgressWord | null;
		said: string;
		/** What opens the turn the session waits on, for a reader it waits on. */
		opens?: ReactNode;
		/** Whether a reader is told of the words as they change. */
		spoken?: boolean;
	},
) {
	return (
		<LiveStatus
			progress={progress}
			said={said}
			context={<ContextUse context={value.context} />}
			stop={null}
			title={value.harness}
			spoken={spoken}
			opens={opens}
			className="live-session-status"
		/>
	);
}
