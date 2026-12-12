// The live objects a line links, drawn under its text. Each registered link
// draws one view and follows its object at the brief depth while the view is
// on or near the screen. A change to an object repaints that view alone: the
// bubble holds only the line's links, which do not change with the object.
// The opened view is a chunk of its own. Reaching for a line's card starts its download, and once
// it is here the line holds its closed view so opening shows it at once.
// What the views draw stands in the line's place (`place.ts`). This is a
// chunk of its own that the first line linking an object loads (`LiveLines.tsx`),
// and Settings loads it for the bots a workspace keeps, which it draws the same way.
import { lazy, memo, Suspense, useCallback, useId, useMemo, useState } from "react";
import { BOT_KIND } from "../../../lib/application_data.ts";
import { liveOpenedFallback, liveOpenedPart } from "../../../lib/text/live.ts";
import { liveLoading } from "../../../lib/text/live_parts.ts";
import { loadLiveOpened } from "../chunks.ts";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { useOpenModal } from "../modal.ts";
import { RowChange } from "../panes/log_row.ts";
import type { Wanted } from "../session/managed/following.ts";
import { botKind } from "./bot/kind.ts";
import { useFollowedFrame } from "./followed_frame.ts";
import type { LiveLineKind } from "./kind.ts";
import { liveKind } from "./kinds.ts";
import type { LiveLinesProps } from "./LiveLines.tsx";
import { LiveLinesBox } from "./LiveLinesBox.tsx";
import { LiveLineView } from "./LiveLineView.tsx";
import { LiveNote } from "./LiveNote.tsx";
import { useNearScreen } from "./near_screen.ts";
import { OpenedCard } from "./OpenedCard.tsx";
import { LivePlaceProvider, useLinePlace } from "./place.ts";
import { ActAvailable } from "./act.ts";

const LiveOpened = lazy(loadLiveOpened);

function noRetry() {}

/** One followed object as its card, and the view the card opens. It follows
 * the object while `near`. */
function Followed(
	{ word, kind, link, hasText, near }: {
		word: string;
		kind: LiveLineKind;
		link: string;
		hasText: boolean;
		near: boolean;
	},
) {
	const brief = useMemo<Wanted>(() => ({ kind: word, link, depth: "brief", under: [] }), [word, link]);
	const whole = useMemo<Wanted>(() => ({ ...brief, depth: "whole" }), [brief]);
	const { frame, retry } = useFollowedFrame(kind, brief, near);
	const words = useId();
	const [open, setOpen] = useState(false);
	const close = useCallback(() => setOpen(false), []);
	// Whether the opened view is held, which it is from the first open or
	// once a reach for the card has loaded it.
	const [held, setHeld] = useState(false);
	const onReach = useCallback(() => {
		// tolerant: a failed reach leaves the opened view unheld; opening the card holds it, and its error boundary reports the failure.
		void loadLiveOpened().then(() => setHeld(true), () => {});
	}, []);
	const openFrom = useOpenModal();
	const onOpen = useCallback((opener: HTMLElement) =>
		openFrom(opener, () => {
			setHeld(true);
			setOpen(true);
		}), [openFrom]);
	return (
		<>
			{/* A change here repaints this view alone, so the stream sees no line land. */}
			<RowChange of={frame} />
			<ActAvailable value={near}>
				<LiveLineView
					frame={frame}
					words={words}
					hasText={hasText}
					onOpen={onOpen}
					onReach={onReach}
					onRetry={retry}
				/>
			</ActAvailable>
			{held && (
				<ErrorBoundary part={liveOpenedPart}>
					<Suspense
						fallback={
							<OpenedCard kind={kind} title={liveOpenedFallback} open={open} onClose={close} compact>
								<LiveNote note={liveLoading} retry={false} onRetry={noRetry} />
							</OpenedCard>
						}
					>
						<LiveOpened word={word} whole={whole} open={open} onClose={close} />
					</Suspense>
				</ErrorBoundary>
			)}
		</>
	);
}

const LiveLine = memo(
	function LiveLine(
		{ word, kind, line, hasText, convKey, from, lineThread }: {
			word: string;
			kind: LiveLineKind;
			line: string;
			hasText: boolean;
			convKey: string;
			from: string;
			lineThread?: string;
		},
	) {
		const place = useLinePlace(from, convKey, line, lineThread);
		const [ref, near] = useNearScreen<HTMLDivElement>();
		return (
			<LivePlaceProvider value={place}>
				<div className="live-line" ref={ref}>
					<Followed word={word} kind={kind} link={line} hasText={hasText} near={near} />
				</div>
			</LivePlaceProvider>
		);
	},
);

/** One view for each link whose kind this page draws, and nothing for the
 * rest. */
export function LiveLineViews({ links, hasText, convKey, from, lineThread }: LiveLinesProps) {
	const drawn = links.flatMap(([word, link]) => {
		const kind = liveKind(word);
		return kind == null ? [] : [{ word, kind, link }];
	});
	if (drawn.length === 0) return null;
	return (
		<LiveLinesBox hasText={hasText}>
			{drawn.map(({ word, kind, link }) => (
				<LiveLine
					key={`${word} ${link}`}
					word={word}
					kind={kind}
					line={link}
					hasText={hasText}
					convKey={convKey}
					from={from}
					lineThread={lineThread}
				/>
			))}
		</LiveLinesBox>
	);
}

/** A bot the workspace keeps, drawn as a line draws a live object it links,
 * in the line Settings holds for it. Settings shows it whole, so it follows
 * the bot while it is drawn. */
export function KeptBotLine({ link }: { link: string }) {
	return <Followed word={BOT_KIND} kind={botKind} link={link} hasText near />;
}
