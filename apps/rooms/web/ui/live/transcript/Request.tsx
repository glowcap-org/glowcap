// A request the agent made: what it asks, what it offers, and how it stands.
// A reader whose copy holds the request's control answers it here, by a
// choice, by what they write when it takes free text, or by declining. The
// bot settles it, and the settled copy says the answer.
import { createContext, type FormEvent, useContext, useState } from "react";
import { TRANSCRIPT_ANSWER_VERB, TRANSCRIPT_DECLINE_VERB } from "../../../../lib/application_data.ts";
import { liveStatusWords } from "../../../../lib/text/live.ts";
import {
	liveAnswerField,
	liveAnswerLabel,
	liveAnswerSend,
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
import { Button } from "../../Button.tsx";
import { Input } from "../../Input.tsx";
import { RichText } from "../../panes/RichText.tsx";
import { type ControlPress, ControlRefused, useControl } from "../control.tsx";
import { useAct } from "../act.ts";
import type { LiveCall } from "../kind.ts";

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

export function Request({ request, entry }: { request: TranscriptRequest; entry: TranscriptEntry }) {
	const call = useContext(RequestCall);
	const requestOpen = openRequest(entry);
	const waiting = requestOpen?.control ?? null;
	const control = useControl(call, waiting, TRANSCRIPT_ANSWER_VERB);
	const decline = useControl(call, waiting, TRANSCRIPT_DECLINE_VERB);
	// An asker whose copy holds no call of the request answers by an act on
	// its step. Declining is the control's alone.
	const asker = useContext(RequestAsker);
	const act = useAct(
		"answer",
		control == null && asker && entry.label === QUESTION && requestOpen != null,
		(answer) => answerAct(entry.id, answer),
	);
	const answer = control ?? act;
	if (answer == null) return <Settled request={request} entry={entry} />;
	const busy = answer.busy || decline?.busy === true;
	const declining = decline != null && (
		<Button
			variant="link"
			className="live-act"
			disabled={busy}
			onClick={() => void decline.run("")}
		>
			{liveDecline}
		</Button>
	);
	// Declining is the quiet way out, so it follows the choices on their row
	// instead of standing apart as if it were the answer.
	return (
		<div className="live-request">
			<Prompt request={request} entry={entry} />
			{request.choices.length > 0 && (
				<div role="group" aria-label={liveChoicesLabel} className="live-request-acts">
					{request.choices.map((choice, at) => (
						<Button
							key={at}
							variant="quiet"
							size="small"
							disabled={busy}
							onClick={() => void answer.run(answered(at, ""))}
						>
							{choice}
						</Button>
					))}
					{!request.free_text && declining}
				</div>
			)}
			{request.free_text && <Written answer={answer} busy={busy} />}
			{(request.free_text || request.choices.length === 0) && <div className="live-request-acts">{declining}
			</div>}
			<ControlRefused press={answer.why === "" ? decline : answer} />
		</div>
	);
}

/** What the request asks, unless the step's own name already says it. The
 * agent writes it as it writes what it says, so a command it names reads as
 * code rather than in backticks. */
function Prompt({ request, entry }: { request: TranscriptRequest; entry: TranscriptEntry }) {
	if (request.prompt === entry.title) return null;
	return (
		<div className="live-text">
			<RichText text={request.prompt} nick="" />
		</div>
	);
}

/** The field a free-text request is answered in. */
function Written({ answer, busy }: { answer: ControlPress; busy: boolean }) {
	const [text, setText] = useState("");
	const send = (event: FormEvent) => {
		event.preventDefault();
		if (text.trim() !== "") void answer.run(answered(null, text));
	};
	return (
		<form className="live-request-written" onSubmit={send}>
			<Input
				aria-label={liveAnswerField}
				value={text}
				disabled={busy}
				onChange={(event) => setText(event.target.value)}
			/>
			<Button variant="quiet" type="submit" busy={answer.busy} disabled={busy || text.trim() === ""}>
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
				: <p className="live-aside">{entry.ended == null ? liveAskWaiting : liveStatusWords[entry.status]}</p>}
		</div>
	);
}
