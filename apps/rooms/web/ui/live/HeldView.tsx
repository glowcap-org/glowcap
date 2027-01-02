// The opened view of a live object: a modal that follows it whole, only while
// it is open. Its head holds the kind's glyph, the title, and the dismiss,
// with what the object exactly is beneath the title, and its foot how the
// work stands and what it runs within. An object opened beneath it opens in a
// view of its own over this one.
//
// One card stands from the press to the dismiss. The code that draws the
// record (`LiveOpened.tsx`) and the object's first copy arrive inside it, in
// either order, so nothing a reader is looking at is replaced.
import { useCallback, useEffect, useMemo, useState } from "react";
import { THREAD_KIND, TRANSCRIPT_KIND } from "../../../lib/generated/application_data.ts";
import type { TurnPlace } from "../../../lib/live/thread.ts";
import { liveOpenedFallback, liveOpenedLoadFailed, liveOpenedPart } from "../../../lib/text/live.ts";
import { reloadNow } from "../browser/opening_screen.ts";
import { CrashCard, ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { useRoomsStore } from "../state/use_state.ts";
import { useOpenModal } from "../behavior/modal.ts";
import type { Opened, Wanted } from "../session/following.ts";
import { useRequestReload } from "../behavior/request_reload.ts";
import { useFollowedFrame } from "./followed_frame.ts";
import type { Frame } from "./frame.ts";
import { type LiveLineKind, type LiveUnder, UNDRAWN } from "./kind.ts";
import { type BeneathView, useOpenedModule } from "./opened_module.ts";
import { OpenedCard, openedHead, OpenedWaiting } from "./OpenedCard.tsx";
import { turnLink, useLivePlace } from "./place.ts";
import type { PublishedSelection } from "./transcript/PublishedWithin.tsx";
import { AnswerCard, useAnswerCard } from "./transcript/unsent_answers.ts";

const session: LiveLineKind = { icon: "session", shape: "conversation", read: () => null };

const WAITING: Frame = { form: "waiting" };
const LOST: Frame = { form: "note", note: liveOpenedLoadFailed, retry: true };

interface Held {
	/** The kind of the object, which `whole` names at the whole depth. */
	word: string;
	/** The glyph and shape the card opens with, for a caller that knows its kind. */
	kind?: LiveLineKind;
	whole: Wanted;
	open: boolean;
	onClose: () => void;
}

export function HeldView({ word, kind: supplied, whole, open, onClose }: Held) {
	const kind = supplied ?? (word === THREAD_KIND ? session : UNDRAWN);
	return (
		<ErrorBoundary
			part={liveOpenedPart}
			fallback={(card) => (
				<OpenedCard kind={kind} title={liveOpenedFallback} form="note" open={open} onClose={onClose}>
					{card}
				</OpenedCard>
			)}
		>
			<OpenedView word={word} kind={kind} whole={whole} open={open} onClose={onClose} />
		</ErrorBoundary>
	);
}

function OpenedView({ word, kind, whole, open, onClose }: Required<Held>) {
	const module = useOpenedModule();
	const here = module === "lost" ? null : module;
	// The object last opened beneath this one stays chosen while its view
	// closes, so the view keeps what it drew until it is gone.
	const [beneath, setBeneath] = useState<{ view: BeneathView; open: boolean } | null>(null);
	const closeBeneath = useCallback(
		() => setBeneath((was) => was == null || !was.open ? was : { ...was, open: false }),
		[],
	);
	const openFrom = useOpenModal();
	const store = useRoomsStore();
	const place = useLivePlace();
	const conversation = place?.conv;
	const room = place?.room != null;
	const standing = place?.thread !== undefined;
	const openBeneath = useCallback(
		(opened: Opened, opener: HTMLElement, turn?: TurnPlace | null, publicWatch?: boolean) => {
			const publicTurn = publicWatch === true && turn?.line != null && conversation != null
				? turnLink(
					store.get().histories.get(conversation) ?? [],
					turn.line,
					room,
					standing ? turn.actLink : undefined,
				)
				: undefined;
			openFrom(opener, () => setBeneath({ view: { opened, turn, publicTurn }, open: true }));
		},
		[openFrom, store, conversation, room, standing],
	);
	const openPublication = useCallback(
		(publication: PublishedSelection, opener: HTMLElement) =>
			openFrom(opener, () => setBeneath({ view: { publication }, open: true })),
		[openFrom],
	);
	// Closing this view closes the one beneath it, so reopening this one shows
	// it alone.
	useEffect(() => {
		if (!open) closeBeneath();
	}, [open, closeBeneath]);
	const under = useMemo<LiveUnder | null>(
		() =>
			here == null ? null : {
				parent: open ? whole : null,
				sessionFallback: open && whole.kind === TRANSCRIPT_KIND
					? <here.PublishedWithin turn={whole} onOpen={openPublication} />
					: null,
				draws: (linked) => here.openedKind(linked) != null,
				drawStanding: (opened, draw) => (
					<here.Standing parent={whole} opened={opened} on={open}>{draw}</here.Standing>
				),
				open: openBeneath,
			},
		[here, whole, open, openBeneath, openPublication],
	);
	// The object is asked for at the press, so its copy and the code that
	// draws it travel together.
	const drawn = useFollowedFrame(here?.openedKind(word) ?? UNDRAWN, whole, open, under);
	const frame = module === "lost" ? LOST : here == null ? WAITING : drawn.frame;
	const { title, rest, settings } = openedHead(frame);
	const { answers, close } = useAnswerCard(open, onClose);
	const requestReload = useRequestReload();
	return (
		<OpenedCard
			kind={kind}
			title={title}
			rest={rest}
			settings={settings}
			form={frame.form}
			open={open}
			onClose={close}
		>
			{module === "lost"
				? (
					<CrashCard
						part={liveOpenedPart}
						message={liveOpenedLoadFailed}
						onRetry={() => void requestReload(reloadNow)}
					/>
				)
				: here == null || frame.form === "waiting"
				? <OpenedWaiting />
				: (
					<AnswerCard value={answers}>
						<here.LiveOpenedView frame={frame} onRetry={drawn.retry} />
					</AnswerCard>
				)}
			{here != null && frame.form !== "reading" && <here.WrittenAnswers written={answers.written} />}
			{here != null && beneath != null && (
				<here.Beneath
					whole={whole}
					view={beneath.view}
					open={open && beneath.open}
					onClose={closeBeneath}
				/>
			)}
		</OpenedCard>
	);
}
