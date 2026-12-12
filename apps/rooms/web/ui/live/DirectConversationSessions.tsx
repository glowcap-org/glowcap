// Read a direct conversation's session and recover any suspended questions
// only after the reader opens a DM.
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { THREAD_KIND } from "../../../lib/application_data.ts";
import { liveDirectContinuationEmpty, liveDirectContinuationRecovered } from "../../../lib/text/live.ts";
import type { Conv } from "../conversation.ts";
import { ContinuedDirectNotice, ContinuedDirectRecord, ContinuedDirectTurn } from "./ContinuedDirectTurn.tsx";
import { useDirectSession } from "./direct_session.ts";
import { SessionRow } from "./SessionRow.tsx";

const COMPLETION_ANNOUNCEMENT_MS = 3000;

export default function DirectConversationSessions(
	{ conv, mobile }: { conv: Extract<Conv, { type: "dm" }>; mobile: boolean },
) {
	const direct = useDirectSession(conv.persistId);
	const route = direct?.route;
	const link = direct?.link;
	const standing = useMemo(() =>
		route == null || link === undefined ? undefined : link == null ? [] : [{
			author: route,
			word: null,
			kind: THREAD_KIND,
			nick: conv.id,
			link,
		}], [route, link, conv.id]);
	return (
		<SessionRow
			conv={conv}
			mobile={mobile}
			standing={standing}
			continued={direct != null && (
				<ContinuedDirectTurns
					key={JSON.stringify([direct.route, direct.generation])}
					watches={direct.continued}
					conv={conv}
					mobile={mobile}
					recovery={direct.recovery}
					completed={direct.recoveryCompleted}
				/>
			)}
		/>
	);
}

/** An open record stays selected on the same reciprocal route after the
 * recovery list stops advertising it. A route change drops this subtree. */
function ContinuedDirectTurns(
	{ watches, conv, mobile, recovery, completed }: {
		watches: readonly string[];
		conv: Extract<Conv, { type: "dm" }>;
		mobile: boolean;
		recovery: { retry: (() => void) | null; pending: boolean } | null;
		completed: boolean;
	},
) {
	const [selected, select] = useState<{ link: string; open: boolean } | null>(null);
	const turns = useRef<HTMLDivElement>(null);
	const focusedRetryForm = useRef<HTMLFormElement | null>(null);
	const retryRef = useCallback((button: HTMLButtonElement | null) => {
		if (button == null) return;
		return () => {
			// Read focus just before React removes Retry, after the reader had
			// the whole request to move elsewhere.
			focusedRetryForm.current = document.activeElement === button ? button.closest("form") : null;
		};
	}, []);
	useLayoutEffect(() => {
		const form = focusedRetryForm.current;
		focusedRetryForm.current = null;
		if (!completed || form == null || document.activeElement !== document.body) return;
		const answers = turns.current?.querySelectorAll<HTMLButtonElement>("button[data-asks]") ?? [];
		const field = form.querySelector<HTMLTextAreaElement>(".composer-input textarea");
		const target = [...answers, field].find((control) =>
			control?.isConnected && !control.disabled && !control.closest("[inert]") &&
			control.checkVisibility({ visibilityProperty: true })
		);
		target?.focus();
	}, [completed]);
	const [announcement, setAnnouncement] = useState("");
	const reply = !completed ? "" : watches.length > 0 ? liveDirectContinuationRecovered : liveDirectContinuationEmpty;
	useEffect(() => {
		setAnnouncement(reply);
		if (reply === "") return;
		const timer = setTimeout(() => setAnnouncement(""), COMPLETION_ANNOUNCEMENT_MS);
		return () => clearTimeout(timer);
	}, [reply]);
	return (
		<>
			{watches.length > 0 && (
				<div className="live-sessions">
					<div className="live-continued-turns" ref={turns}>
						{watches.map((link) => (
							<ContinuedDirectTurn
								key={link}
								link={link}
								poster={conv.id}
								conversation={conv.key}
								mobile={mobile}
								open={selected?.link === link && selected.open}
								onOpen={() => select({ link, open: true })}
							/>
						))}
					</div>
				</div>
			)}
			{recovery != null && (
				<ContinuedDirectNotice retry={recovery.retry} pending={recovery.pending} retryRef={retryRef} />
			)}
			<span className="unseen" role="status">{announcement}</span>
			{selected != null && (
				<ContinuedDirectRecord
					key={selected.link}
					link={selected.link}
					poster={conv.id}
					conversation={conv.key}
					listed={watches.includes(selected.link)}
					open={selected.open}
					onClose={() => select({ link: selected.link, open: false })}
				/>
			)}
		</>
	);
}
