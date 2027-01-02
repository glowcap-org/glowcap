// A request the agent made: what it asks, what it offers, and how it stands.
// A reader whose copy holds the request's control answers it here, by a
// choice, by what they write when it takes free text, or by declining. The
// bot settles it, and the settled copy says the answer.
//
// A pressed choice, or an answer sent in writing, holds every act of the
// request until the followed copy shows the request's control changed, or the
// call is refused. A control call confirms the agent response was sent. What
// was pressed keeps the keyboard while it is held, and when the request
// settles and its choices go, the keyboard stays in the record.
import {
	createContext,
	type FormEvent,
	type ReactNode,
	useContext,
	useEffectEvent,
	useId,
	useLayoutEffect,
	useRef,
	useState,
} from "react";
import { TRANSCRIPT_ANSWER_VERB, TRANSCRIPT_DECLINE_VERB } from "../../../../lib/generated/application_data.ts";
import { liveAnswerRefused, liveDeclineRefused, liveStatusWords } from "../../../../lib/text/live.ts";
import {
	liveAnswerField,
	liveAnswerLabel,
	liveAnswerSend,
	liveAnswerSendUnconfirmed,
	liveAskWaiting,
	liveChoicesLabel,
	liveDecline,
} from "../../../../lib/text/live_opened.ts";
import {
	openRequest,
	QUESTION,
	type TranscriptEntry,
	type TranscriptRequest,
} from "../../../../lib/live/transcript.ts";
import { Button } from "../../controls/Button.tsx";
import { Input } from "../../controls/Input.tsx";
import { RichText } from "../../message/RichText.tsx";
import { ControlRefused, useControl } from "../control.tsx";
import { useAct } from "../act.ts";
import type { LiveCall } from "../kind.ts";
import { useUnsavedForm } from "../../behavior/commitment.tsx";
import { useAnswer } from "./unsent_answers.ts";
import { WrittenAnswer } from "./WrittenAnswers.tsx";

/** The calls the record's view makes, for the requests among its steps. */
export const RequestCall = createContext<LiveCall | null>(null);

/** Whether the reader asked the turn whose record holds the requests. */
export const RequestAsker = createContext(false);

/** An answer's body: the index of a choice, or what the reader wrote. */
function answered(choice: number | null, text: string): string {
	return JSON.stringify({ choice, text });
}

/** The body of the act that answers the request the step numbered `entry`
 * asks. Every reader's copy numbers its steps, and only the operator's shows
 * the request's control, so an act names the step. */
export function answerAct(entry: number, answer: string): string {
	return JSON.stringify({ entry, answer: JSON.parse(answer) });
}

/** Which choice a reader gave as an answer, or that they wrote one. */
type Given = number | "written";
/** An answer a reader gave: the step whose request it answers, and the
 * reference of the control the copy showed then. */
type HeldAnswer = { readonly entry: number; readonly control: number | null; readonly at: Given };

/** Which answer is still held: one given for the step `entry` under the
 * control `control` the copy still shows, whose call was not refused. */
export function heldAnswer(
	held: HeldAnswer | null,
	entry: number,
	control: number | null,
	refused: boolean,
): Given | null {
	if (held == null || refused || held.entry !== entry || held.control !== control) return null;
	return held.at;
}

export function Request({ request, entry }: { request: TranscriptRequest; entry: TranscriptEntry }) {
	// Words being written outlast a break in the connection. They are sent once
	// the request can be answered again.
	const { text, standing, write, stand } = useAnswer(entry.id);
	const promptId = useId();
	const call = useContext(RequestCall);
	const requestOpen = openRequest(entry);
	const waiting = requestOpen?.control ?? null;
	const control = useControl(call, waiting, TRANSCRIPT_ANSWER_VERB, liveAnswerRefused, requestOpen != null);
	const decline = useControl(call, waiting, TRANSCRIPT_DECLINE_VERB, liveDeclineRefused);
	// An asker whose copy holds no call of the request answers by an act on
	// its step. Declining is the control's alone.
	const asker = useContext(RequestAsker);
	const act = useAct(
		"answer",
		control == null && asker && entry.label === QUESTION && requestOpen != null,
		(answer) => answerAct(entry.id, answer),
		{ onLate: () => stand("unsent") },
	);
	const answer = control ?? act;
	const written = text !== "" && request.free_text && requestOpen != null;
	const reference = waiting?.reference ?? null;
	// An answer sent before the record was drawn again is held as it was. An act
	// has no control to show it was taken, so it can be sent again.
	const [again, setAgain] = useState(standing === "sent");
	const [held, setHeld] = useState<HeldAnswer | null>(
		again ? { entry: entry.id, control: reference, at: "written" } : null,
	);
	const refused = answer != null && answer.why !== "";
	const freed = refused || (again && standing !== "sent") || (control == null && answer?.busy !== true);
	const given = heldAnswer(held, entry.id, reference, freed);
	const sending = given === "written";
	useUnsavedForm(written && !(sending && answer?.busy !== true));
	// One being sent holds no view open. Refused after that, a notice says so.
	const sent = sending || (again && !refused && standing === "sent");
	// The question can end first. Words that are not its answer are kept: those
	// on their way may still be refused, and the unsent stay in view.
	const missed = requestOpen == null && text.trim() !== "" && request.answer?.text.trim() !== text.trim();
	const ended = missed && standing === "unsent";
	const stands = written ? sent ? "sent" : "unsent" : missed ? standing : null;
	const restand = useEffectEvent(stand);
	useLayoutEffect(() => restand(stands), [entry.id, stands]);
	if (answer == null && !written) {
		return (
			<>
				<Settled request={request} entry={entry} />
				{ended && <WrittenAnswer text={text} />}
			</>
		);
	}
	const pressed = sending ? null : given;
	const busy = answer?.busy === true || decline?.busy === true || given != null;
	const declining = decline != null && (
		<Button
			variant="link"
			className="live-act"
			busy={decline.busy}
			disabled={busy}
			onClick={() => {
				// The request says one refusal at a time, the last press's.
				setHeld(null);
				answer?.clear();
				void decline.run("");
			}}
		>
			{liveDecline}
		</Button>
	);
	const give = (at: Given, body: string) => {
		decline?.clear();
		setAgain(false);
		setHeld({ entry: entry.id, control: reference, at });
		// The record can go while the answer is on its way. Refused then, the
		// words are unsent again.
		void answer?.run(body).then(() => {
			if (at === "written" && answer.owner.why !== "") stand("unsent");
		});
	};
	// Declining is the quiet way out, so it follows the choices on their row
	// instead of standing apart as if it were the answer.
	return (
		<div className="live-request">
			<Prompt request={request} entry={entry} id={promptId} />
			{request.choices.length > 0 && (
				<Choices
					choices={request.choices}
					labelledBy={prompted(request, entry) ? promptId : null}
					pressed={pressed}
					busy={busy || answer == null}
					onPress={(at) => give(at, answered(at, ""))}
				>
					{!request.free_text && declining}
				</Choices>
			)}
			{request.free_text && (
				<Written
					text={text}
					onText={(text) => {
						setAgain(false);
						write(text);
					}}
					onSend={answer == null ? null : () => give("written", answered(null, text))}
					sending={sending}
					busy={busy}
				/>
			)}
			{(request.free_text || request.choices.length === 0) && <div className="live-request-acts">{declining}
			</div>}
			<ControlRefused press={refused ? answer : decline} />
		</div>
	);
}

/** The request's choices, named by its question where the request draws
 * one. The pressed choice is busy while it is held, and the others are
 * disabled. When the choices go with the focus among them, the record's
 * region takes it, as the typing field's does (`TerminalOpened.tsx`). */
function Choices(
	{ choices, labelledBy, pressed, busy, onPress, children }: {
		choices: readonly string[];
		/** The id of the drawn question, or null when the step's name says it. */
		labelledBy: string | null;
		/** The choice held, or null. */
		pressed: number | null;
		busy: boolean;
		onPress: (at: number) => void;
		children: ReactNode;
	},
) {
	const group = useRef<HTMLDivElement>(null);
	useLayoutEffect(() => {
		const element = group.current;
		return () => {
			if (element == null || !element.contains(document.activeElement)) return;
			element.closest<HTMLElement>(".live-scroll")?.focus({ preventScroll: true });
		};
	}, []);
	return (
		<div
			ref={group}
			role="group"
			aria-label={labelledBy == null ? liveChoicesLabel : undefined}
			aria-labelledby={labelledBy ?? undefined}
			className="live-request-acts"
		>
			{choices.map((choice, at) => (
				<Button
					key={at}
					variant="quiet"
					size="small"
					busy={pressed === at}
					disabled={busy && pressed !== at}
					onClick={() => onPress(at)}
				>
					{choice}
				</Button>
			))}
			{children}
		</div>
	);
}

/** Whether the request draws its question, which it does unless the step's
 * own name already says it. */
function prompted(request: TranscriptRequest, entry: TranscriptEntry): boolean {
	return request.prompt !== entry.title;
}

/** What the request asks, unless the step's own name already says it. The
 * agent writes it as it writes what it says, so a command it names reads as
 * code rather than in backticks. */
function Prompt({ request, entry, id }: { request: TranscriptRequest; entry: TranscriptEntry; id?: string }) {
	if (!prompted(request, entry)) return null;
	return (
		<div className="live-text" id={id}>
			<RichText text={request.prompt} nick="" />
		</div>
	);
}

/** The field a free-text request is answered in. While what was written is
 * `sending`, the field keeps the keyboard and holds its text, because Enter in
 * it is the submit. Another act of the request, `busy`, takes it out of reach.
 * With no `onSend` nothing can take the answer, and the words wait. */
export function Written(
	{ text, onText, onSend, sending, busy }: {
		text: string;
		onText: (text: string) => void;
		onSend: (() => void) | null;
		sending: boolean;
		busy: boolean;
	},
) {
	const send = (event: FormEvent) => {
		event.preventDefault();
		if (text.trim() !== "") onSend?.();
	};
	return (
		<form className="live-request-written" onSubmit={send}>
			<Input
				aria-label={liveAnswerField}
				value={text}
				busy={sending}
				disabled={busy}
				onChange={(event) => onText(event.target.value)}
			/>
			<Button
				variant="quiet"
				type="submit"
				busy={sending}
				disabled={busy || onSend == null || text.trim() === ""}
			>
				{liveAnswerSend}
			</Button>
		</form>
	);
}

/** A request this reader cannot answer, or one that settled. One that ended
 * with no answer to show, declined or closed with its work, says the step's
 * status in words. */
function Settled({ request, entry }: { request: TranscriptRequest; entry: TranscriptEntry }) {
	const { choices, answer } = request;
	const picked = answer?.choice == null ? undefined : choices[answer.choice];
	const said = [picked, answer?.text].filter((part) => part != null && part !== "").join(": ");
	return (
		<div className="live-request">
			<Prompt request={request} entry={entry} />
			{choices.length > 0 && (
				<ul aria-label={liveChoicesLabel} className="live-choices">
					{choices.map((choice, at) => <li key={at}>{choice}</li>)}
				</ul>
			)}
			{said !== ""
				? (
					<p className="live-answer">
						<span className="live-label">{liveAnswerLabel}</span> {said}
					</p>
				)
				: (
					<p className="live-aside">
						{entry.status === "failed"
							? liveAnswerSendUnconfirmed
							: entry.ended == null
							? liveAskWaiting
							: liveStatusWords[entry.status]}
					</p>
				)}
		</div>
	);
}
