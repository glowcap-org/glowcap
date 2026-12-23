// The opened view of a live object: a modal that follows it whole, only
// while it is open. Its head holds the kind's glyph, the title, and the
// dismiss, with what the object exactly is beneath the title, and its foot how
// the work stands and what it runs within. An object opened beneath it opens in a view of its own over
// this one. This module and the kinds it draws load as their own chunk when a
// reader first reaches for a line (`chunks.ts`).
import { useCallback, useEffect, useMemo, useState } from "react";
import { TRANSCRIPT_KIND } from "../../../lib/application_data.ts";
import type { TurnPlace } from "../../../lib/live/thread.ts";
import { useRoomsProjection } from "../hooks.ts";
import { useOpenModal } from "../modal.ts";
import type { Opened, Wanted } from "../session/managed/following.ts";
import { useFollowedFrame } from "./followed_frame.ts";
import type { Frame } from "./frame.ts";
import type { LiveKind, LiveUnder } from "./kind.ts";
import { LiveOpenedView, openedHead } from "./LiveOpenedView.tsx";
import { OpenedCard } from "./OpenedCard.tsx";
import { openedKind } from "./opened_kinds.ts";
import { LivePlaceProvider, turnLink, useLivePlace, useTurnPlace } from "./place.ts";
import { AnswerCard, useAnswerCard } from "./transcript/unsent_answers.ts";
import { WrittenAnswers } from "./transcript/WrittenAnswers.tsx";
import PublishedWithin, {
	type PublishedSelection,
	publishedSelectionAt,
	usePublishedRoute,
} from "./transcript/PublishedWithin.tsx";

/** `whole` is the object `word` names, followed at the whole depth. */
export function LiveOpened(
	{ word, whole, open, onClose }: { word: string; whole: Wanted; open: boolean; onClose: () => void },
) {
	const kind = openedKind(word);
	return kind == null ? null : <OpenedView kind={kind} whole={whole} open={open} onClose={onClose} />;
}

function OpenedView(
	{ kind, whole, open, onClose }: { kind: LiveKind; whole: Wanted; open: boolean; onClose: () => void },
) {
	// The object last opened beneath this one stays chosen while its view
	// closes, so the view keeps what it drew until it is gone.
	const [beneath, setBeneath] = useState<
		(
			| { opened: Opened; turn?: TurnPlace | null; publicTurn?: string }
			| { publication: PublishedSelection }
		) & { open: boolean } | null
	>(null);
	const closeBeneath = useCallback(
		() => setBeneath((was) => was == null || !was.open ? was : { ...was, open: false }),
		[],
	);
	const openFrom = useOpenModal();
	const projection = useRoomsProjection();
	const place = useLivePlace();
	const conversation = place?.conv;
	const room = place?.room != null;
	const standing = place?.thread !== undefined;
	const openBeneath = useCallback(
		(opened: Opened, opener: HTMLElement, turn?: TurnPlace | null, publicWatch?: boolean) => {
			const publicTurn = publicWatch === true && turn?.line != null && conversation != null
				? turnLink(
					projection.get().histories.get(conversation) ?? [],
					turn.line,
					room,
					standing ? turn.actLink : undefined,
				)
				: undefined;
			openFrom(opener, () => setBeneath({ opened, open: true, turn, publicTurn }));
		},
		[openFrom, projection, conversation, room, standing],
	);
	const openPublication = useCallback(
		(publication: PublishedSelection, opener: HTMLElement) =>
			openFrom(opener, () => setBeneath({ publication, open: true })),
		[openFrom],
	);
	// Closing this view closes the one beneath it, so reopening this one shows
	// it alone.
	useEffect(() => {
		if (!open) closeBeneath();
	}, [open, closeBeneath]);
	const under = useMemo<LiveUnder>(
		() => ({
			parent: open ? whole : null,
			sessionFallback: open && whole.kind === TRANSCRIPT_KIND
				? <PublishedWithin turn={whole} onOpen={openPublication} />
				: null,
			draws: (word) => openedKind(word) != null,
			useStanding: (opened) => useStanding(whole, opened, open),
			open: openBeneath,
		}),
		[whole, open, openBeneath, openPublication],
	);
	const { frame, retry } = useFollowedFrame(kind, whole, open, under);
	const { title, rest, settings, compact } = openedHead(frame);
	const { answers, close } = useAnswerCard(open, onClose);
	return (
		<OpenedCard
			kind={kind}
			title={title}
			rest={rest}
			settings={settings}
			open={open}
			compact={compact}
			onClose={close}
		>
			<AnswerCard value={answers}>
				<LiveOpenedView frame={frame} onRetry={retry} />
				{frame.form !== "reading" && <WrittenAnswers written={answers.written} />}
			</AnswerCard>
			{beneath != null && ("publication" in beneath
				? (
					<PublishedSessionView
						key={beneath.publication.wanted.link}
						selection={beneath.publication}
						turn={whole}
						open={open && beneath.open}
						onClose={closeBeneath}
					/>
				)
				: (
					<Beneath
						whole={whole}
						opened={beneath.opened}
						turn={beneath.turn}
						publicTurn={beneath.publicTurn}
						open={open && beneath.open}
						onClose={closeBeneath}
					/>
				))}
		</OpenedCard>
	);
}

function PublishedSessionView({ selection, turn, open, onClose }: {
	selection: PublishedSelection;
	turn: Wanted;
	open: boolean;
	onClose: () => void;
}) {
	const route = usePublishedRoute(selection.place.conv);
	const place = useLivePlace();
	const selected = publishedSelectionAt(selection, turn, place, route);
	useEffect(() => {
		if (open && selected == null) onClose();
	}, [open, selected, onClose]);
	if (selected == null || place == null) return null;
	const position = { ...selected.place, reader: place.reader, seatAuthor: place.seatAuthor };
	return (
		<LivePlaceProvider value={position}>
			<LiveOpened word={selected.wanted.kind} whole={selected.wanted} open={open} onClose={onClose} />
		</LivePlaceProvider>
	);
}

/** A kind no row names, which reads nothing, so an object this view cannot
 * draw is never followed. */
const UNDRAWN: LiveKind = { icon: "steps", shape: "read", read: () => null };

/** How the object opened at `opened` beneath `parent` stands. It is followed
 * briefly, through the whole copy of `parent` the opened view holds, and only
 * while that is followed (`on`): a view closing keeps its last drawing, but
 * nothing beneath it can be asked for any longer. */
function useStanding(parent: Wanted, opened: Opened, on: boolean): Frame | null {
	const kind = openedKind(opened.kind);
	const { number, kind: word } = opened;
	const wanted = useMemo<Wanted>(
		() => ({ ...parent, depth: "brief", under: [...parent.under, { number, kind: word }] }),
		[parent, number, word],
	);
	const { frame } = useFollowedFrame(kind ?? UNDRAWN, wanted, on && kind != null);
	return kind == null ? null : frame;
}

function Beneath(
	{ whole, opened, turn, publicTurn, open, onClose }: {
		whole: Wanted;
		opened: Opened;
		turn?: TurnPlace | null;
		publicTurn?: string;
		open: boolean;
		onClose: () => void;
	},
) {
	const { kind: word } = opened;
	const wanted = useMemo<Wanted>(
		() =>
			publicTurn == null
				? { ...whole, under: [...whole.under, opened] }
				: { link: publicTurn, kind: word, depth: "whole", under: [] },
		[whole, opened, word, publicTurn],
	);
	const view = <LiveOpened word={word} whole={wanted} open={open} onClose={onClose} />;
	return turn === undefined ? view : <UnderTurn turn={turn} watchedLink={publicTurn}>{view}</UnderTurn>;
}

function UnderTurn({ turn, watchedLink, children }: {
	turn: TurnPlace | null;
	watchedLink?: string;
	children: ReturnType<typeof LiveOpened>;
}) {
	return <LivePlaceProvider value={useTurnPlace(turn, watchedLink)}>{children}</LivePlaceProvider>;
}
