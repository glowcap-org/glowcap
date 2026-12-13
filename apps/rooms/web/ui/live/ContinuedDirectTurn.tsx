// A resumed DM has a turn watch of its own. The reader can open the active
// turn without looking up the old agent line or its containing session.
import { type Ref, useContext, useMemo } from "react";
import { TRANSCRIPT_KIND } from "../../../lib/application_data.ts";
import { parseTranscript } from "../../../lib/live/transcript.ts";
import {
	liveDirectContinuationChecking,
	liveDirectContinuationEmpty,
	liveDirectContinuationFound,
	liveDirectContinuationLoading,
	liveDirectContinuationRetrying,
	liveDirectContinuationUnconfirmed,
} from "../../../lib/text/live.ts";
import { useConversationPosting, useFollowedBy } from "../hooks.ts";
import { useOpenModal } from "../modal.ts";
import { useProgress } from "../presentation.ts";
import { useManagedSessionOrNull } from "../session/managed/context.tsx";
import { ActAvailable } from "./act.ts";
import { followProblem } from "./frame.ts";
import { HeldView } from "./HeldView.tsx";
import { LiveNote } from "./LiveNote.tsx";
import { LivePlaceProvider, useLinePlace } from "./place.ts";
import { SessionChipView } from "./SessionStanding.tsx";
import { isClosed, progressText } from "./transcript/progress.ts";
import { liveStepNow } from "./transcript/TranscriptLine.tsx";
import { waitingNotice, waitingSaid, waitsOf, waitsOnReader } from "./transcript/waiting.ts";

export function ContinuedDirectNotice({ retry, pending, retryRef }: {
	retry: (() => void) | null;
	pending: boolean;
	retryRef: Ref<HTMLButtonElement>;
}) {
	return (
		<LiveNote
			note={retry == null
				? liveDirectContinuationChecking
				: pending
				? liveDirectContinuationRetrying
				: liveDirectContinuationUnconfirmed}
			retry={retry != null}
			onRetry={() => retry?.()}
			retryBusy={pending}
			retryRef={retryRef}
			spoken
		/>
	);
}

/** Announce the result of finding the links before any individual follow settles. */
export function ContinuedDirectResult({ found }: { found: boolean | null }) {
	return (
		<span className="unseen" role="status">
			{found == null ? "" : found ? liveDirectContinuationFound : liveDirectContinuationEmpty}
		</span>
	);
}

export function ContinuedDirectTurn(
	{ link, poster, conversation, mobile, open, onOpen }: {
		link: string;
		poster: string;
		conversation: string;
		mobile: boolean;
		open: boolean;
		onOpen: () => void;
	},
) {
	const openFrom = useOpenModal();
	const managed = useManagedSessionOrNull();
	const following = managed?.following ?? null;
	const place = useLinePlace(poster, conversation, link);
	const acts = useContext(ActAvailable);
	const canPost = useConversationPosting(conversation);
	const wanted = useContinuedWatch(link);
	const followed = useFollowedBy(following, wanted);
	const problem = followProblem(followed);
	const loading = useProgress(
		followed == null || followed.phase === "asking" ||
			(followed.phase === "stopped" && followed.stopped === "opening"),
	);
	const transcript = followed?.phase === "following" ? parseTranscript(followed.copy.state) : null;
	const active = transcript != null && !isClosed(transcript.head.progress) ? transcript : null;
	const progress = active?.head.progress;
	const waits = active != null && progress === "waiting"
		? waitsOf(active, followed?.phase === "following" && followed.calls)
		: null;
	const at = canPost && acts ? place : null;
	const waitsOn = progress === "waiting" ? waitingSaid(waits, at, waitingNotice(active?.entries.at(-1))) : undefined;
	const said = active == null || progress === "waiting"
		? null
		: liveStepNow(active)?.title ?? progressText(active.head.progress);
	return (
		<>
			{!open && problem != null && (
				<LiveNote
					{...problem}
					onRetry={() => following?.retry(wanted)}
					spoken
				/>
			)}
			{!open && loading && (
				<LiveNote note={liveDirectContinuationLoading} retry={false} onRetry={() => {}} spoken />
			)}
			{active != null && (
				<SessionChipView
					poster={poster}
					room={null}
					mobile={mobile}
					opensRecord
					standing={{
						progress: progress === "working" || progress === "waiting" ? progress : null,
						asks: waitsOnReader(waits, at),
						said,
						context: null,
						waitsOn,
					}}
					onOpen={(opener) => openFrom(opener, onOpen)}
				/>
			)}
		</>
	);
}

function useContinuedWatch(link: string) {
	return useMemo(() => ({ kind: TRANSCRIPT_KIND, link, depth: "whole" as const, under: [] }), [link]);
}

/** The selected record keeps its exact watch through the dialog's close. */
export function ContinuedDirectRecord({ link, poster, conversation, listed, open, onClose }: {
	link: string;
	poster: string;
	conversation: string;
	listed: boolean;
	open: boolean;
	onClose: () => void;
}) {
	const base = useLinePlace(poster, conversation, link);
	const place = useMemo(() => ({ ...base, thread: null }), [base]);
	const acts = useContext(ActAvailable);
	const wanted = useContinuedWatch(link);
	return (
		<LivePlaceProvider value={place}>
			<ActAvailable.Provider value={listed && acts}>
				<HeldView word={TRANSCRIPT_KIND} whole={wanted} open={open} onClose={onClose} />
			</ActAvailable.Provider>
		</LivePlaceProvider>
	);
}
