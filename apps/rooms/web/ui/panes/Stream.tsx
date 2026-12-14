// The conversation column: the log, the join card, the jump-to-latest button,
// and the composer.
//
// This is where scrolling is owned, and it is owned in one place because the
// region that scrolls is not the same element on both layouts. On a wide screen
// the log has its own overflow area and the composer stands below it. On a phone
// the whole document scrolls, the way a native chat does. Every read and every
// write goes through `scroller`, so there is one answer to "where are we"
// rather than one per caller.

import type React from "react";
import { jumpToLatest, subjectChange, subjectClear, subjectCopyLink } from "../../../lib/text/controls.ts";
import { dropToAttach, latestMessages } from "../../../lib/text/page.ts";
import { useCallback, useLayoutEffect, useMemo, useRef, useState } from "react";
import { CAUGHT_UP, type Conv, conversationTakesFiles, NO_HISTORY } from "../conversation.ts";
import type { DirId, DirView, LiveRooms, SessionPhase } from "../directory.ts";
import type { SendControlPolicy } from "../send_controls.ts";
import type { DirectoryDestinationContext, JoinAnswers, JoinResolution } from "../joining.ts";
import { Log } from "./Log.tsx";
import { Composer } from "./Composer.tsx";
import { ConvIntro } from "./ConvIntro.tsx";
import { ConversationSessions } from "../live/ConversationSessions.tsx";
import { JoinCard } from "../cards/JoinCard.tsx";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { RichText } from "./RichText.tsx";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useRoomsSession } from "../controller/session.ts";
import { IconButton } from "../IconButton.tsx";
import { JumpToLatest } from "../JumpToLatest.tsx";
import { CopyButton } from "../Copy.tsx";
import type { Subject } from "../../../lib/room/subject.ts";
import { Icon } from "../icons.tsx";
import { useRoomsState, useSessionPaused } from "../hooks.ts";
import { SessionPausedNotice } from "./SessionPausedNotice.tsx";
import { OPEN, still } from "../motion.ts";
import { ScrollMemory } from "../scroll_memory.ts";
import { phoneLayout } from "../store/projection.ts";
import { PRESENTATION, useProgress } from "../presentation.ts";
import { useModalLayerUp } from "../modal.ts";
import { type LogRow, LogRowContext } from "./log_row.ts";
import {
	awayFrom,
	fadeAppendedMessages,
	followsLogEnd,
	type LogStanding,
	LogStood,
	overhang,
	type Place,
	place,
	readingEnd,
	stand,
	travel,
} from "./log_travel.tsx";
import { type ConversationPublications, ConversationSettingsContext } from "./conversation_settings.ts";
import { onNextFrame, PendingPass } from "./pending_pass.ts";

export function Stream(
	{
		canInteract,
		conv,
		nick,
		liveRooms,
		reachable,
		join,
		joinResolution,
		dirs,
		directoryContext,
		composerEnabled,
		composerPhase,
		composerAvailability,
		ignored,
		sendControls,
		mobile,
		over,
	}: {
		canInteract: boolean;
		conv: Conv | null;
		nick: string;
		liveRooms: LiveRooms;
		reachable: ReadonlySet<string>;
		/** Every join-card field with the evidence behind it, resolved from the
		 * act the reader arrived by. */
		join: JoinAnswers;
		joinResolution: JoinResolution;
		/** Passed straight through to the join card, which offers the directories
		 * this tab already holds under its address field. */
		dirs: ReadonlyMap<DirId, DirView>;
		directoryContext: DirectoryDestinationContext;
		composerEnabled: boolean;
		/** What the conversation's directory is doing, for the field to say when it
		 * cannot be used. */
		composerPhase: SessionPhase;
		composerAvailability: string;
		/** Names this window is not showing, straight through to the log. */
		ignored: ReadonlySet<string>;
		sendControls: SendControlPolicy;
		mobile: boolean;
		/** The shell has drawn its list or a sheet over the page on a phone. */
		over: boolean;
	},
) {
	const browser = useRoomsBrowser();
	const accessBlocked = useSessionPaused();
	const session = useRoomsSession();
	const layered = useModalLayerUp(mobile);
	// Only the line being changed is read here. The rest of the draft changes on every keystroke and is
	// the composer's to read.
	const changing = useRoomsState((state) => conv == null ? undefined : state.drafts.get(conv.key)?.changing);
	const [publications, publishSessions] = useState<ConversationPublications | null>(null);
	const settings = useMemo(() => ({
		canInteract,
		nick,
		liveRooms,
		reachable,
		composerEnabled,
		composerPhase,
		composerAvailability,
		ignored,
		sendControls,
		mobile,
		Log,
		Composer,
		publications,
		publishSessions,
	}), [
		canInteract,
		nick,
		liveRooms,
		reachable,
		composerEnabled,
		composerPhase,
		composerAvailability,
		ignored,
		sendControls,
		mobile,
		publications,
	]);
	const history = useRoomsState((state) => conv == null ? NO_HISTORY : state.histories.get(conv.key) ?? NO_HISTORY);
	const unread = useRoomsState((state) => conv == null ? CAUGHT_UP : state.unreads.get(conv.key) ?? CAUGHT_UP);
	const log = useRef<HTMLElement>(null);
	// The region the log scrolls in on a wide screen, which ends where the
	// composer's band begins.
	const region = useRef<HTMLDivElement>(null);
	// Whether the reader was at the end of the conversation before whatever just
	// happened. Content growing does not raise a scroll event, so this is read at
	// scroll time and consulted afterwards: it answers "were they pinned", which is
	// the question, rather than "are they pinned now", which is always false the
	// moment a message lands.
	const pinned = useRef(true);
	// Where the last scroll left the region, so the next one says which way the
	// reader moved.
	const lastTop = useRef(0);
	// The conversation on screen, read through a ref rather than depended on.
	// A member coming online replaces it; a typing flag and a composer
	// keystroke do not. Its readers below measure the scroll region, which forces
	// layout. Only arriving somewhere new, and a line landing, are worth that.
	const latest = useRef(conv);
	latest.current = conv;
	// Where each recent conversation was left, so coming back returns to the
	// message being read rather than the bottom. Closed conversations leave the
	// store, while ScrollMemory keeps this long-lived view bounded independently.
	const positions = useRef(new ScrollMemory());
	const seen = useRef<{ key: string | null; count: number; lastId: number | undefined }>({
		key: null,
		count: 0,
		lastId: undefined,
	});
	// Where the log's rows stood before the commit that just changed it.
	const stood = useRef<LogStanding | null>(null);
	// What a reader away from the end is reading. A scroll position is a
	// place only in the region and at the width it was read in.
	const reading = useRef<Place | null>(null);
	const [showJump, setShowJump] = useState(false);
	// A read of earlier history says so once it has run long enough to be a
	// wait, as every other wait on the page does. A read that ends sooner
	// draws nothing, so the log is not built around a placeholder and then
	// rebuilt without it.
	const readingEarlier = useProgress(
		conv?.type === "room" && conv.earlierHistory === "loading",
		PRESENTATION.busy,
		conv?.key,
	);

	const scroller = useCallback((): Element | null => {
		return mobile ? document.scrollingElement ?? document.documentElement : region.current;
	}, [mobile]);

	// How far a scroll position is from the end of the conversation, which
	// leaves out what a row of the log on its way to its place is drawn past
	// it (`overhang`).
	const fromEnd = useCallback((e: Element, top: number): number => {
		return e.scrollHeight - overhang(log.current) - top - e.clientHeight;
	}, []);
	const atBottom = useCallback((): boolean => {
		const e = scroller();
		return !e || readingEnd(fromEnd(e, e.scrollTop), false);
	}, [scroller, fromEnd]);

	// Whether the scroll the reader just made leaves them reading the end.
	const scrolledToEnd = useCallback((e: Element): boolean => {
		const movedUp = e.scrollTop < lastTop.current;
		lastTop.current = e.scrollTop;
		return readingEnd(fromEnd(e, e.scrollTop), movedUp);
	}, [fromEnd]);

	// On a phone the page is the scroll region, and a layer drawn over it is as
	// tall as the window: a dialog, or the list or sheet the shell says is
	// `over` it. A write to the page's scroll under that layer moves the
	// browser's toolbar, which resizes the window and so the layer. A write
	// skipped under the layer is owed: the page's end, or the position
	// recalled for a conversation shown under it, and it is paid when the
	// layer goes.
	const covered = over || layered;
	const coveredNow = useRef(covered);
	coveredNow.current = covered;
	const owed = useRef<"end" | number | null>(null);

	const toEnd = useCallback((e: Element): void => {
		if (coveredNow.current) {
			owed.current = "end";
			return;
		}
		const reach = overhang(log.current);
		e.scrollTop = reach === 0 ? e.scrollHeight : e.scrollHeight - reach - e.clientHeight;
	}, []);

	// Everything that puts the end of the conversation back on screen comes
	// through here: the composer changing height, the keyboard settling, the jump
	// button, arriving somewhere new, and a row that grew where it stands.
	//
	// With no conversation there is no end to go to, and this must do nothing at
	// all. The composer's own resize observer calls it as the composer goes away
	// with the room being left, and on the phone the scroll region is the page
	// itself, so the join screen standing in for the conversation was sent to the
	// end of a document taller than the window and its card started above the
	// fold.
	const keepLatestInView = useCallback((force?: boolean) => {
		const e = scroller();
		if (!e || latest.current === null || !(force || pinned.current)) return;
		toEnd(e);
		pinned.current = true;
		setShowJump(false);
	}, [scroller, toEnd]);

	// What the reader's scroll says: whether they are still at the end, and
	// where this conversation has been left. Away from the end it also says
	// what they are reading, found by halving the log's rows.
	const heard = useCallback((e: Element) => {
		pinned.current = scrolledToEnd(e);
		reading.current = pinned.current ? null : place(log.current);
		if (seen.current.key) positions.current.remember(seen.current.key, e.scrollTop);
		if (pinned.current) setShowJump(false);
	}, [scrolledToEnd]);

	// A phone turned across the width where the layout changes swaps which
	// region scrolls. A turn that stays inside one layout keeps its region,
	// and nothing here runs. The new region starts wherever the browser put
	// it, which is no scroll of the reader's. A reader at the end is still at
	// the end, and one reading earlier lines is put back on the line they
	// were on. When that line has left the log, or no scroll here ever said
	// where they were, the page has no place to put back, so they arrive at
	// the end as at a conversation they have not read.
	//
	// A layer that rises takes the reader's last scroll with it: the browser
	// reports a scroll a frame later, and under the layer no scroll is heard.
	//
	// Where the layer's going puts the page's end back, the rows glide there
	// from where they stood, as they do for a line that lands. This runs before
	// the effect that answers `stood`, so each row is read where it ends. Only
	// the conversation on show since the layer rose glides: one shown under
	// the layer is placed with no travel, since the reader never saw it
	// anywhere else, or saw it where another left the page. One that arrives
	// as the layer goes owes nothing: what was owed was the last one's, and
	// arriving places this one.
	const wasCovered = useRef(false);
	const coveredOver = useRef<string | null>(null);
	const lastScroller = useRef<Element | null>(null);
	useLayoutEffect(() => {
		const e = scroller();
		const last = lastScroller.current;
		lastScroller.current = e;
		if (e && last !== null && last !== e) {
			const kept = pinned.current ? null : reading.current;
			const by = kept && awayFrom(log.current, kept, mobile);
			// A recalled position this visit has not shown yet stays owed, and
			// goes to the new region as one recalled after the turn would. Any
			// other position owed was one in the region that scrolled before.
			const recalled = kept === null && !pinned.current && typeof owed.current === "number";
			if (!recalled) {
				if (typeof owed.current === "number") owed.current = null;
				if (by == null) keepLatestInView(true);
				else if (covered) owed.current = e.scrollTop + by;
				else e.scrollTop += by;
			}
			lastTop.current = e.scrollTop;
		}
		if (!wasCovered.current && covered) {
			coveredOver.current = seen.current.key;
			if (e && e.scrollTop !== lastTop.current) heard(e);
		}
		if (wasCovered.current && !covered) {
			const due = owed.current;
			owed.current = null;
			if (e && latest.current !== null && seen.current.key === latest.current.key) {
				if (coveredOver.current === seen.current.key) stood.current ??= stand(log.current);
				if (typeof due === "number") {
					e.scrollTop = due;
					pinned.current = atBottom();
					lastTop.current = e.scrollTop;
					setShowJump(!pinned.current && seen.current.count > 0);
				} else keepLatestInView(due === "end");
			}
		}
		wasCovered.current = covered;
	}, [covered, scroller, mobile, heard, atBottom, keepLatestInView]);

	// One listener for both scroll regions. It records where this conversation has
	// been left and whether the reader is still at the end. Under a layer the
	// reader cannot scroll the page, so a move there is the browser's, as
	// when it clamps the page to a shorter conversation. So is a move while
	// the layout has turned and the page has not yet drawn it: the region
	// read here no longer scrolls, and would say the reader is at its end.
	useLayoutEffect(() => {
		const onScroll = () => {
			const e = scroller();
			if (e && !coveredNow.current && phoneLayout() === mobile) heard(e);
		};
		const own = region.current;
		own?.addEventListener("scroll", onScroll, { passive: true });
		addEventListener("scroll", onScroll, { passive: true });
		return () => {
			own?.removeEventListener("scroll", onScroll);
			removeEventListener("scroll", onScroll);
		};
	}, [scroller, heard, mobile]);

	// Arriving at a conversation, and every line that lands while you are in one.
	// Both are the same question, what should be on screen now, so they are one
	// effect rather than an append path and a switch path that have to agree.
	const key = conv?.key ?? null;
	const count = history.length;
	// The second pass is the arriving conversation's. Declared ahead of the
	// effect below, its cleanup runs before that effect starts the next pass, so
	// a switch inside the frame takes the pass back instead of forcing the new
	// conversation to its end over the position it recalled.
	const arrival = useRef(new PendingPass(onNextFrame));
	const logReveal = useRef<Animation | undefined>(undefined);
	useLayoutEffect(() => {
		const pass = arrival.current;
		return () => pass.cancel();
	}, [key]);
	useLayoutEffect(() => {
		const e = scroller();
		if (!e) return;
		// Same answer as `keepLatestInView`, because this writes the position
		// itself: leaving a conversation changes the key exactly as arriving at
		// one does, and there is nothing here to arrive at.
		if (key === null) {
			logReveal.current?.cancel();
			logReveal.current = undefined;
			seen.current = { key, count, lastId: undefined };
			pinned.current = true;
			owed.current = null;
			setShowJump(false);
			return;
		}
		const last = history[count - 1];
		if (seen.current.key !== key) {
			const saved = positions.current.recall(key);
			// The pin belongs to this conversation, and under a layer the page
			// is not written, so what it owes is this conversation's. A
			// conversation left at its end follows the lines that land in it.
			pinned.current = saved === undefined || readingEnd(fromEnd(e, saved), false);
			reading.current = null;
			owed.current = null;
			if (coveredNow.current) coveredOver.current = null;
			if (saved === undefined) toEnd(e);
			else if (coveredNow.current) owed.current = saved;
			else e.scrollTop = saved;
			// A long conversation may not have finished laying out yet, especially
			// on the phone's page scroll, so a second pass on the next frame actually
			// reaches the end instead of falling a screen short.
			if (saved === undefined) arrival.current.start(() => keepLatestInView(true));
			// The new log fades and rises at its final width. The roster control
			// is the only action that animates the conversation's width.
			const lines = log.current;
			if (lines !== null) {
				const running = logReveal.current?.playState === "running" ? getComputedStyle(lines) : null;
				const opacity = running?.opacity ?? .5;
				const translate = running?.translate ?? "0 var(--motion-rise)";
				logReveal.current?.cancel();
				logReveal.current = still() ? undefined : lines.animate([
					{ opacity, translate },
					{ opacity: 1, translate: "0 0" },
				], OPEN);
			}
		} else {
			const before = seen.current;
			if (followsLogEnd(pinned.current, count !== before.count, last)) toEnd(e);
			// A new tail can replace old lines when scrollback is full.
			if (log.current !== null && last?.id !== before.lastId) {
				const oldTail = history.findLastIndex((item) => item.id === before.lastId);
				if (oldTail >= 0 || before.count === 0) fadeAppendedMessages(log.current, history.slice(oldTail + 1));
			}
		}
		seen.current = { key, count, lastId: last?.id };
		// A reader pinned to the end stays pinned under a layer, which kept the
		// page from following it.
		if (!coveredNow.current) pinned.current = atBottom();
		lastTop.current = e.scrollTop;
		setShowJump(!pinned.current && count > 0);
	}, [key, count, history, scroller, atBottom, fromEnd, toEnd, keepLatestInView]);

	// What the log is given to draw. Its rows are read before a commit that
	// replaces one of these values, and before no other.
	const drawn = { conv, history, unread, nick, sendControls, ignored, changing, readingEarlier };
	// The welcome card is the main chat's own, so it stands before the lines
	// from here. Made once per conversation object so the log keeps its memo.
	const intro = useMemo(() => conv == null ? null : <ConvIntro conv={conv} />, [conv]);

	// Sends the rows from where they stood, once, to where the log now puts
	// them. It does nothing unless a reading was taken, and one is taken only
	// when the log changed.
	const answer = useCallback(() => {
		const was = stood.current;
		stood.current = null;
		if (was != null && log.current != null) travel(log.current, was);
	}, []);
	// This effect follows the one that writes the scroll position, so `travel`
	// measures each row where it ends. It runs at every commit.
	useLayoutEffect(answer);

	// A row that changes size where it stands draws from its own reading of
	// the store, so this component may not be in its commit. The reading is
	// taken once however many rows change together, and it is answered after
	// the commit: by the effect above when that runs, which is after it has
	// written the scroll position, and otherwise here before anything is
	// painted.
	const row = useMemo<LogRow>(() => ({
		changing() {
			stood.current ??= stand(log.current);
		},
		changed() {
			keepLatestInView();
			queueMicrotask(answer);
		},
	}), [keepLatestInView, answer]);

	// Dropping a file anywhere over the conversation posts it, which is where a
	// person aims. The counter is what makes the highlight survive dragging over
	// a child element: `dragleave` fires as the pointer crosses into one, so a
	// boolean would flicker off under the cursor.
	const [dragDepth, setDragDepth] = useState(0);
	// A drop is caught wherever the composer is live, so the browser never
	// opens the file and throws the page away. The invitation to drop is
	// drawn only where the file can actually go; elsewhere the drop lands on
	// the same admission the picker uses, which says why in the log.
	const dropEnabled = composerEnabled && conv?.type !== "directory";
	const dropInvited = dropEnabled && conversationTakesFiles(conv);
	const carriesFiles = (e: React.DragEvent): boolean => [...e.dataTransfer.types].includes("Files");

	const subjectDraft = conv?.type === "room" && conv.subject !== undefined ? subjectCommand(conv.subject) : null;
	return (
		<ConversationSettingsContext.Provider value={settings}>
			<div
				className={dragDepth > 0 ? "stream dropping" : "stream"}
				onDragEnter={(e) => {
					if (!dropEnabled || !carriesFiles(e)) return;
					e.preventDefault();
					if (dropInvited) setDragDepth((depth) => depth + 1);
				}}
				onDragOver={(e) => {
					// Without this the browser keeps its own default, which is to open the
					// file and throw the page away.
					if (dropEnabled && carriesFiles(e)) e.preventDefault();
				}}
				onDragLeave={() => setDragDepth((depth) => Math.max(0, depth - 1))}
				onDrop={(e) => {
					if (!dropEnabled || !carriesFiles(e)) return;
					e.preventDefault();
					setDragDepth(0);
					browser.addFiles([...e.dataTransfer.files]);
				}}
			>
				<div id="dropHint" className="drop-hint" aria-hidden="true">
					<span className="drop-hint-chip">
						<Icon name="clip" size={16} />
						{dropToAttach}
					</span>
				</div>
				{
					/* What the room is about, above what is being said in it. Drawn only
			    when there is one, because a bar reserving space for nothing is a
			    permanent reminder that a room has said nothing.

			    The description reads as rich text like any other line, so a URL in
			    it is a link here as everywhere else. A subject's own link names an
			    object hosted elsewhere, and the bar offers it to copy: the room
			    shares it and never calls it.

			    The way to change it appears for a reader the room handed that
			    ability to, and for nobody else. Not a permission being checked:
			    the button is drawn from what this membership was answered with,
			    which is the same reason `/subject` is on their list of commands and
			    missing from somebody else's. Both buttons write the command rather than
			    acting on their own, so a subject is amended, or taken down, where text is
			    written, and there is one path rather than two. */
				}
				{conv?.type === "room" && conv.subject !== undefined && (
					<div id="subject" className="subject">
						<div className="subject-said" title={conv.subject.description}>
							<RichText text={conv.subject.description} nick={nick} />
						</div>
						{conv.subject.link !== undefined && (
							<CopyButton text={conv.subject.link} label={subjectCopyLink} size="small" variant="ghost" />
						)}
						{canInteract && conv.grants.has("subject") && (
							<>
								{subjectDraft !== null && (
									<IconButton
										icon="pencil"
										label={subjectChange}
										size="small"
										variant="ghost"
										onClick={() => session.setDraft(subjectDraft)}
									/>
								)}
								<IconButton
									icon="close"
									label={subjectClear}
									size="small"
									variant="ghost"
									onClick={() => session.setDraft("/subject -")}
								/>
							</>
						)}
					</div>
				)}
				<LogStood log={log} conversation={key} drawn={drawn} into={stood} />
				{
					/* The region the log scrolls in, then the composer below it. The
				   region ends where the composer's band begins, so the last line
				   stops clear of the field at any height of the band. */
				}
				<div className="log-scroll" ref={region}>
					<ErrorBoundary part="message log">
						<LogRowContext.Provider value={row}>
							<Log ref={log} id="log" {...drawn} lead={intro} hidden={conv === null} />
						</LogRowContext.Provider>
					</ErrorBoundary>
					{conv === null && accessBlocked && <SessionPausedNotice card />}
					{conv === null && !accessBlocked && (
						<JoinCard
							canInteract={canInteract}
							answers={join}
							resolved={joinResolution}
							dirs={dirs}
							directoryContext={directoryContext}
						/>
					)}
				</div>
				<div className="scroll-foot">
					<JumpToLatest
						id="jump"
						label={latestMessages}
						name={jumpToLatest}
						show={showJump}
						stream={log}
						onJump={() => keepLatestInView(true)}
					/>
					<Composer
						canInteract={canInteract}
						conv={conv}
						nick={nick}
						liveRooms={liveRooms}
						reachable={reachable}
						mobile={mobile}
						enabled={composerEnabled}
						phase={composerPhase}
						availability={composerAvailability}
						keepLatestInView={keepLatestInView}
						beside={<ConversationSessions conv={conv} mobile={mobile} />}
					/>
				</div>
			</div>
		</ConversationSettingsContext.Provider>
	);
}

/** The `/subject` command that sets `subject` again, or null when typing
 * cannot reproduce it: the command trims what it reads, and a lone `-` takes
 * the subject down. Offering a draft that changes the subject on Enter would
 * be worse than offering none. */
function subjectCommand(subject: Subject): string | null {
	const { description, link } = subject;
	if (description !== description.trim() || (link === undefined && description === "-")) return null;
	return link === undefined ? `/subject ${description}` : `/subject ${link} ${description}`;
}
