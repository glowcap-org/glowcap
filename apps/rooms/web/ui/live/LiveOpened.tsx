// The opened view of a live object: a modal that follows it whole, only
// while it is open. Its head holds the kind's glyph, the title, and the
// dismiss, with what the object exactly is beneath the title, and its foot how
// the work stands and what it runs within. An object opened beneath it opens in a view of its own over
// this one. This module and the kinds it draws load as their own chunk when a
// reader first reaches for a line (`chunks.ts`).
import { useCallback, useEffect, useMemo, useState } from "react";
import type { LineRef } from "../../../lib/live/line_ref.ts";
import { useOpenModal } from "../modal.ts";
import type { Opened, Wanted } from "../session/managed/following.ts";
import { useFollowedFrame } from "./followed_frame.ts";
import type { Frame } from "./frame.ts";
import type { LiveKind, LiveUnder } from "./kind.ts";
import { LiveOpenedView, openedHead } from "./LiveOpenedView.tsx";
import { OpenedCard } from "./OpenedCard.tsx";
import { openedKind } from "./opened_kinds.ts";
import { LivePlaceProvider, useTurnPlace } from "./place.ts";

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
	const [beneath, setBeneath] = useState<{ opened: Opened; open: boolean; turnLine?: LineRef | null } | null>(null);
	const openFrom = useOpenModal();
	const openBeneath = useCallback(
		(opened: Opened, opener: HTMLElement, turnLine?: LineRef | null) =>
			openFrom(opener, () => setBeneath({ opened, open: true, turnLine })),
		[openFrom],
	);
	// Closing this view closes the one beneath it, so reopening this one shows
	// it alone.
	useEffect(() => {
		if (!open) setBeneath((was) => was == null || !was.open ? was : { ...was, open: false });
	}, [open]);
	const under = useMemo<LiveUnder>(
		() => ({
			parent: open ? whole : null,
			draws: (word) => openedKind(word) != null,
			useStanding: (opened) => useStanding(whole, opened, open),
			open: openBeneath,
		}),
		[whole, open, openBeneath],
	);
	const { frame, retry } = useFollowedFrame(kind, whole, open, under);
	const { title, rest, settings } = openedHead(frame);
	return (
		<OpenedCard
			kind={kind}
			title={title}
			rest={rest}
			settings={settings}
			open={open}
			onClose={onClose}
		>
			<LiveOpenedView frame={frame} onRetry={retry} />
			{beneath != null && (
				<Beneath
					whole={whole}
					opened={beneath.opened}
					turnLine={beneath.turnLine}
					open={open && beneath.open}
					onClose={() => setBeneath({ ...beneath, open: false })}
				/>
			)}
		</OpenedCard>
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
	{ whole, opened, turnLine, open, onClose }: {
		whole: Wanted;
		opened: Opened;
		turnLine?: LineRef | null;
		open: boolean;
		onClose: () => void;
	},
) {
	const { kind: word } = opened;
	const wanted = useMemo<Wanted>(
		() => ({ ...whole, under: [...whole.under, opened] }),
		[whole, opened],
	);
	const view = <LiveOpened word={word} whole={wanted} open={open} onClose={onClose} />;
	return turnLine === undefined ? view : <UnderTurn line={turnLine}>{view}</UnderTurn>;
}

function UnderTurn({ line, children }: { line: LineRef | null; children: ReturnType<typeof LiveOpened> }) {
	return <LivePlaceProvider value={useTurnPlace(line)}>{children}</LivePlaceProvider>;
}
