// What an opened view draws once it has loaded: the kinds it knows, the record
// itself, and the objects opened beneath it. `HeldView.tsx` owns the card and
// is there from the press, so this chunk, which a reader's first reach for a
// line loads (`opened_module.ts`), only fills a card that already stands.
import { type ReactNode, useEffect, useMemo } from "react";
import type { TurnPlace } from "../../../lib/live/thread.ts";
import type { Opened, Wanted } from "../session/following.ts";
import { useFollowedFrame } from "./followed_frame.ts";
import type { Frame } from "./frame.ts";
import { HeldView } from "./HeldView.tsx";
import { UNDRAWN } from "./kind.ts";
import type { BeneathView } from "./opened_module.ts";
import { openedKind } from "./opened_kinds.ts";
import { LivePlaceProvider, useLivePlace, usePublicTurnPlace } from "./place.ts";
import { type PublishedSelection, publishedSelectionAt, usePublishedRoute } from "./transcript/PublishedWithin.tsx";

export { LiveOpenedView } from "./LiveOpenedView.tsx";
export { default as PublishedWithin } from "./transcript/PublishedWithin.tsx";
export { WrittenAnswers } from "./transcript/WrittenAnswers.tsx";
export { openedKind };

/** The object last opened over a view that follows `whole`, in a card of its own. */
export function Beneath({ whole, view, open, onClose }: {
	whole: Wanted;
	view: BeneathView;
	open: boolean;
	onClose: () => void;
}) {
	return "publication" in view
		? (
			<PublishedSession
				key={view.publication.wanted.link}
				selection={view.publication}
				turn={whole}
				open={open}
				onClose={onClose}
			/>
		)
		: (
			<BeneathObject
				key={`${view.opened.kind} ${view.opened.number} ${view.publicTurn ?? ""}`}
				whole={whole}
				opened={view.opened}
				turn={view.turn}
				publicTurn={view.publicTurn}
				open={open}
				onClose={onClose}
			/>
		);
}

/** The view of an object whose kind is named by `word`, or nothing for a kind no row draws. */
function Drawn({ whole, word: requested, open, onClose }: {
	whole: Wanted;
	word?: string;
	open: boolean;
	onClose: () => void;
}) {
	const word = requested ?? whole.kind;
	const kind = openedKind(word);
	return kind == null ? null : <HeldView word={word} kind={kind} whole={whole} open={open} onClose={onClose} />;
}

function PublishedSession({ selection, turn, open, onClose }: {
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
			<Drawn whole={selected.wanted} open={open} onClose={onClose} />
		</LivePlaceProvider>
	);
}

/** How the object opened at `opened` beneath `parent` stands. It is followed
 * briefly, through the whole copy of `parent` the opened view holds, and only
 * while that is followed (`on`): a view closing keeps its last drawing, but
 * nothing beneath it can be asked for any longer. */
export function Standing(
	{ parent, opened, on, children }: {
		parent: Wanted;
		opened: Opened;
		on: boolean;
		children: (frame: Frame | null) => ReactNode;
	},
) {
	const kind = openedKind(opened.kind);
	const { number, kind: word } = opened;
	const wanted = useMemo<Wanted>(
		() => ({ ...parent, depth: "brief", under: [...parent.under, { number, kind: word }] }),
		[parent, number, word],
	);
	const { frame } = useFollowedFrame(kind ?? UNDRAWN, wanted, on && kind != null);
	return children(kind == null ? null : frame);
}

function BeneathObject(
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
	const view = <Drawn whole={wanted} word={word} open={open} onClose={onClose} />;
	return turn === undefined ? view : <UnderTurn turn={turn} watchedLink={publicTurn}>{view}</UnderTurn>;
}

function UnderTurn({ turn, watchedLink, children }: {
	turn: TurnPlace | null;
	watchedLink?: string;
	children: ReactNode;
}) {
	return (
		<LivePlaceProvider value={usePublicTurnPlace(useLivePlace(), turn, watchedLink)}>{children}</LivePlaceProvider>
	);
}
