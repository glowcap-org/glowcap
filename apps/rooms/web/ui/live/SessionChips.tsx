// The way into each agent session in a conversation: one chip for each bot
// whose newest line links a turn, in the field's own row of tools beside its
// send. The field is one way to talk to a bot, by a line, and the chip the
// other, so both stand where a reader writes, and a turn that works or waits
// shows beside the newest lines. The chip says whose session it is, how it
// stands, and how full its context is, and opens the session's own view.
// While the session's turn waits on this reader, the chip says so and opens
// that turn's record, where they answer, so the question is one press from
// the main chat. Everyone else reads whom the turn waits for.
//
// A room may hold dozens of bots, so the row leads with the sessions that
// need the reader: one waiting on their answer, then one waiting on anybody,
// then one at work, then the ready ones, newest first within each. Chips the
// row has no width for, and the sessions past the ones the page follows,
// stand behind a count at the row's end, which opens a menu of every session.
// A lone session's chip also says the step at work. With more, each chip
// keeps its mark, name, and figure, and the menu says the rest.
//
// The row stands in the field's form, but the chips are not the form's in
// React's tree: the composer draws what stands beside its send from outside
// the form (`Composer.tsx`). Events in a session's view climb React's tree, so
// a session's own send never reaches the conversation's form.
//
// The page reaches a session only through a turn: a turn's head links the
// session it ran in, and the session lists its turns. So a chip follows the
// bot's newest linked turn whole, since the session is asked for only through
// the whole copy of the turn it stands beneath (`following.ts`), then the
// session, and the session's newest turn briefly. While that turn waits, the chip also
// follows it whole, since only a whole copy holds the request and the lines
// that asked the turn, which say whether this reader may answer it
// (`transcript/waiting.ts`). Each follow is shared with any view that wants
// the same object. A session that ended or went away draws no chip.
import {
	lazy,
	memo,
	type ReactNode,
	Suspense,
	useCallback,
	useEffect,
	useLayoutEffect,
	useMemo,
	useState,
} from "react";
import { THREAD_KIND, TRANSCRIPT_KIND } from "../../../lib/application_data.ts";
import type { ThreadContext, TurnPlace } from "../../../lib/live/thread.ts";
import {
	liveContextUsed,
	liveOpenedFallback,
	liveOpenedPart,
	liveProgressWords,
	liveSessionsLabel,
	liveSessionsMoreName,
	liveSessionTitle,
} from "../../../lib/text/live.ts";
import { liveLoading } from "../../../lib/text/live_parts.ts";
import {
	liveSessionAnswerName,
	liveSessionOpenName,
	liveSessionsAll,
	liveSessionsMore,
} from "../../../lib/text/session_chips.ts";
import { loadLiveOpened } from "../chunks.ts";
import { useChipEntrances } from "./chip_entrance.ts";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { useConversationPosting, useRoomsProjection } from "../hooks.ts";
import { Icon } from "../icons.tsx";
import { MenuLayer, MenuList, MenuRow, useMenu } from "../Menu.tsx";
import { useOpenModal } from "../modal.ts";
import { keyOf, selectedFrom, type Wanted } from "../session/managed/following.ts";
import { sessionWanted } from "./session_thread.ts";
import { useSessionReading } from "./session_reading.ts";
import type { StandingSession } from "./ConversationSessions.tsx";
import type { LiveLineKind } from "./kind.ts";
import { liveKind } from "./kinds.ts";
import { LiveChip, LiveChipFace } from "./LiveChip.tsx";
import { LiveNote } from "./LiveNote.tsx";
import { ProgressMark } from "./Marks.tsx";
import { OpenedCard } from "./OpenedCard.tsx";
import { LivePlaceProvider, turnLink, useLinePlace, usePublicTurnPlace } from "./place.ts";
import { contextFigure, contextPercent } from "./thread/context.ts";
import { waitingSaid, waitsOnReader } from "./transcript/waiting.ts";

const LiveOpened = lazy(loadLiveOpened);

/** The session's glyph while its view loads. */
const SESSION: LiveLineKind = { icon: "session", shape: "conversation", read: () => null };

function noRetry() {}

const transcriptLine = liveKind(TRANSCRIPT_KIND);

/** A turn's glyph while its record loads. */
const TURN: LiveLineKind = transcriptLine ?? SESSION;

/** How a session stands, as its chip draws it. `progress` is null while the
 * session is ready for its next ask. `said` names the step at work or the
 * request it waits on. `asks` marks a request this reader can answer, and
 * `waitsOn` says whom a waiting turn waits for. `stale` marks the last state
 * known of a turn whose follow stopped, which the chip draws dimmed. */
export interface SessionStanding {
	readonly progress: "working" | "waiting" | null;
	readonly stale?: boolean;
	readonly said: string | null;
	readonly asks: boolean;
	readonly context: ThreadContext | null;
	readonly waitsOn?: string;
}

/** The chip for `poster`'s session in `room` (null in a direct message). A
 * phone draws the mark and name alone, and so does a chip among others when
 * `brief`. The accessible name keeps the rest. */
export function SessionChipView(
	{ poster, room, standing, mobile, brief = false, onOpen }: {
		poster: string;
		room: string | null;
		standing: SessionStanding;
		mobile: boolean;
		brief?: boolean;
		onOpen: (opener: HTMLElement) => void;
	},
) {
	const { progress, asks, context } = standing;
	const figure = contextFigure(context);
	return (
		<LiveChip
			progress={progress}
			asks={asks}
			dim={standing.stale === true}
			label={sessionSpoken(poster, room, standing)}
			onOpen={onOpen}
		>
			<SessionFace standing={standing} poster={poster} said={mobile || brief ? null : saidShown(standing)}>
				{mobile ? null : figure?.figure ?? null}
			</SessionFace>
		</LiveChip>
	);
}

/** The words a chip or menu row shows of how its session stands: whom a
 * waiting turn waits for, or the step at work. */
function saidShown({ progress, said, waitsOn }: SessionStanding): string | null {
	return progress === "waiting" ? waitsOn ?? said : said;
}

/** Everything a session's chip or menu row says it is, for a screen reader,
 * and what pressing it opens: the session, or the turn that waits on this
 * reader. */
function sessionSpoken(poster: string, room: string | null, standing: SessionStanding): string {
	const { progress, said, context } = standing;
	const percent = context == null ? null : contextPercent(context);
	return (standing.asks ? liveSessionAnswerName : liveSessionOpenName)([
		liveSessionTitle(poster, room),
		...(progress == null
			? []
			: [progress === "waiting" ? standing.waitsOn ?? liveProgressWords.waiting : liveProgressWords[progress]]),
		...(said == null || progress == null || said === liveProgressWords[progress] ? [] : [said]),
		...(percent == null ? [] : [liveContextUsed(percent)]),
	]);
}

function SessionFace(
	{ standing, poster, said, children }: {
		standing: SessionStanding;
		poster: string;
		said: string | null;
		children: string | null;
	},
) {
	const { progress } = standing;
	return (
		<LiveChipFace
			mark={progress == null ? <Icon name="session" size={14} /> : <ProgressMark word={progress} />}
			name={poster}
			said={said}
			figure={children}
			figureTitle={contextFigure(standing.context)?.title}
		/>
	);
}

/** Which comes first in the row: a session waiting on this reader, then one
 * waiting on anybody, then one at work, then a ready one. */
export function sessionRank({ progress, asks }: Pick<SessionStanding, "progress" | "asks">): number {
	if (asks) return 0;
	if (progress === "waiting") return 1;
	return progress === "working" ? 2 : 3;
}

/** How many of a conversation's sessions the page follows for their chips,
 * newest first. Each costs its session up to four follows (the turn, the
 * session, its newest turn, and that turn whole while it asks), and a session
 * follows at most `MAX_FOLLOWS` (64) objects, which the lines on screen and
 * an opened view share. Eight leave half of them to those. */
export const FOLLOWED_SESSIONS = 8;

/** The posters whose sessions the page follows: those the reader opened from
 * the menu, newest first, then the newest bots, `FOLLOWED_SESSIONS` in all. */
export function followedPosters(posters: readonly string[], picked: readonly string[]): string[] {
	const present = picked.filter((poster) => posters.includes(poster));
	return [...new Set([...present, ...posters])].slice(0, FOLLOWED_SESSIONS);
}

/** What a followed session says up to the row: how it stands, and how to open it. */
interface SessionReport {
	readonly link: string;
	readonly standing: SessionStanding;
	readonly open: (opener: HTMLElement) => void;
}

function sameStanding(a: SessionStanding, b: SessionStanding): boolean {
	return a.progress === b.progress && a.said === b.said && a.asks === b.asks && a.waitsOn === b.waitsOn &&
		a.stale === b.stale &&
		a.context?.used === b.context?.used && a.context?.size === b.context?.size;
}

/** A followed session: what it reports to the row, and its view once opened.
 * `opening` is the control to open it from as soon as it is reached, for a
 * session the reader picked from the menu before the page followed it. It
 * opens even if the session ended, so its view says so, and `opened` says it
 * did. */
const SessionChip = memo(function SessionChip(
	{ id, poster, link, word, conversation, canPost, opening, opened, report, select }: {
		id: string;
		poster: string;
		link: string;
		word?: string | null;
		conversation: string;
		canPost: boolean;
		opening: HTMLElement | null;
		opened: () => void;
		report: (poster: string, report: SessionReport | null) => void;
		select: (opener: HTMLElement, record: SelectedRecord) => void;
	},
) {
	const session = useSessionReading(link, conversation, poster, word, transcriptLine);
	const projection = useRoomsProjection();
	const linePlace = useLinePlace(poster, conversation, link);
	const place = useMemo(() => word === undefined ? linePlace : { ...linePlace, thread: word }, [linePlace, word]);
	const wanted = session.wanted;
	const showing = session.thread?.status === "open" ? session : null;
	const newest = showing?.newest ?? null;
	const progress = newest?.progress === "working" || newest?.progress === "waiting" ? newest.progress : null;
	// While the turn waits, the step it waits on names the request.
	const said = progress == null ? null : newest?.now?.title ?? liveProgressWords[progress];
	// The reader answers a request by its control, which their hold must call,
	// or a question they asked.
	const pending = progress === "waiting" ? showing?.waits ?? null : null;
	const waits = pending == null ? null : { ...pending, control: pending.control && showing?.calls === true };
	const asks = waitsOnReader(waits, canPost ? place : null);
	const waitsOn = progress === "waiting" ? waitingSaid(waits, canPost ? place : null) : undefined;
	// A turn that waits on this reader opens at its record, where they answer,
	// and the session stands a press away at that record's foot.
	const waitingTurn = asks ? showing?.asking ?? null : null;
	const answering = useMemo(
		() => waitingTurn == null ? null : selectedFrom(waitingTurn, showing?.threadChildren),
		[waitingTurn, showing?.threadChildren?.generation, showing?.threadChildren?.token],
	);
	const openingSession = useMemo(
		() => wanted == null ? null : word === undefined ? selectedFrom(wanted, session.turnChildren) : wanted,
		[wanted, word, session.turnChildren?.generation, session.turnChildren?.token],
	);
	const answeringTurn = showing?.thread?.turns.at(-1) ?? null;
	const holdsControl = showing?.thread?.control != null;
	const room = place.room != null;
	const onOpen = useCallback((opener: HTMLElement) => {
		if (answering != null || openingSession == null) {
			const publicTurn = !holdsControl && answeringTurn?.line != null
				? turnLink(
					projection.get().histories.get(conversation) ?? [],
					answeringTurn.line,
					room,
					word === undefined ? undefined : answeringTurn.actLink,
				)
				: undefined;
			const whole = answering == null
				? sessionWanted(link, null).turn
				: publicTurn == null
				? answering
				: sessionWanted(publicTurn, null).turn;
			select(opener, {
				kind: "turn",
				whole,
				poster,
				thread: word,
				turn: answering == null ? null : answeringTurn,
			});
		} else {
			select(opener, { kind: "session", whole: openingSession, poster, thread: word, turn: null });
		}
	}, [
		select,
		openingSession,
		answering,
		answeringTurn,
		holdsControl,
		projection,
		conversation,
		room,
		link,
		poster,
		word,
	]);
	const context = showing?.thread?.context ?? null;
	const live = showing != null;
	const stale = showing?.stale === true;
	const standing = useMemo(() => live ? { progress, stale, said, asks, context, waitsOn } : null, [
		live,
		stale,
		progress,
		said,
		asks,
		context,
		waitsOn,
	]);
	useEffect(() => report(id, standing == null ? null : { link, standing, open: onOpen }), [
		report,
		id,
		link,
		standing,
		onOpen,
	]);
	useEffect(() => () => report(id, null), [report, id]);
	useEffect(() => {
		if (opening == null || (wanted == null && session.turnPending)) return;
		opened();
		onOpen(opening);
	}, [opening, opened, onOpen, wanted, session.turnPending]);
	return null;
});

interface SelectedRecord {
	kind: "session" | "turn";
	whole: Wanted;
	poster: string;
	thread?: string | null;
	turn: TurnPlace | null;
}

/** An opened record belongs to the reader. Its exact watch remains selected
 * even when the room withdraws its listing or publishes a new session. */
function SelectedSession({ record, conversation, open, close }: {
	record: SelectedRecord;
	conversation: string;
	open: boolean;
	close: () => void;
}) {
	const { kind, whole, poster, thread, turn } = record;
	const linePlace = useLinePlace(poster, conversation, whole.link);
	const place = thread === undefined ? linePlace : { ...linePlace, thread };
	const publicTurn = turn != null && whole.under.length === 0 ? whole.link : undefined;
	const turnPlace = usePublicTurnPlace(place, turn, publicTurn);
	const selectedPlace = kind === "turn" && (turn != null || whole.under.length !== 0)
		? turnPlace
		: { ...place, line: whole.link };
	return (
		<LivePlaceProvider value={selectedPlace}>
			<HeldView
				word={kind === "turn" ? TRANSCRIPT_KIND : THREAD_KIND}
				kind={kind === "turn" ? TURN : SESSION}
				whole={whole}
				open={open}
				onClose={close}
			/>
		</LivePlaceProvider>
	);
}

/** A view a chip opened, which loads with the line's opened views. */
function HeldView(
	{ word, kind, whole, open, onClose }: {
		word: string;
		kind: LiveLineKind;
		whole: Wanted;
		open: boolean;
		onClose: () => void;
	},
) {
	return (
		<ErrorBoundary part={liveOpenedPart}>
			<Suspense
				fallback={
					<OpenedCard kind={kind} title={liveOpenedFallback} open={open} onClose={onClose}>
						<LiveNote note={liveLoading} retry={false} onRetry={noRetry} />
					</OpenedCard>
				}
			>
				<LiveOpened word={word} whole={whole} open={open} onClose={onClose} />
			</Suspense>
		</ErrorBoundary>
	);
}

/** How many of `row`'s chips wrapped past its one line, which its clip hides.
 * Each hidden chip is made inert, so neither Tab nor a screen reader reaches
 * a control nobody can see. */
function useHiddenChips(row: HTMLElement | null, order: string): number {
	const [hidden, setHidden] = useState(0);
	useLayoutEffect(() => {
		if (row == null) return;
		const measure = () => {
			const chips = [...row.children].filter((chip) => chip instanceof HTMLElement);
			const top = chips[0]?.offsetTop ?? 0;
			let count = 0;
			for (const chip of chips) {
				const over = chip.offsetTop > top;
				chip.inert = over;
				if (over) count++;
			}
			setHidden(count);
		};
		measure();
		const watching = new ResizeObserver(measure);
		watching.observe(row);
		for (const chip of row.children) watching.observe(chip);
		return () => watching.disconnect();
	}, [row, order]);
	return hidden;
}

/** How a session the page does not follow yet is drawn: by name alone. */
const UNKNOWN: SessionStanding = { progress: null, said: null, asks: false, context: null };

interface Listed {
	readonly id?: string;
	readonly poster: string;
	readonly report: SessionReport | null;
}

/** The count at the row's end and the menu of every session it opens. A
 * session the page does not follow yet is listed by name, and picking it
 * follows it and opens it once it is reached. `among` says chips stand
 * before it, so it counts the sessions past them. Alone it counts them all. */
export function MoreSessions(
	{ count, among, asks, listed, room, mobile, onFollow }: {
		count: number;
		among: boolean;
		asks: boolean;
		listed: readonly Listed[];
		room: string | null;
		mobile: boolean;
		onFollow: (poster: string, opener: HTMLElement) => void;
	},
) {
	const { open, setOpen, holder, trigger, layer } = useMenu();
	const pick = (item: Listed) => {
		setOpen(false);
		// The row goes with the menu, so the keyboard stays on the count, which
		// a closed view hands it back to.
		const opener = trigger.current;
		if (opener == null) return;
		opener.focus();
		if (item.report != null) item.report.open(opener);
		else onFollow(item.id ?? item.poster, opener);
	};
	return (
		<div className="live-sessions-more" ref={holder}>
			<button
				type="button"
				ref={trigger}
				className="live-chip"
				data-asks={asks ? "" : undefined}
				aria-haspopup="menu"
				aria-expanded={open}
				aria-label={liveSessionsMoreName(count, among)}
				onClick={() => setOpen((was) => !was)}
			>
				{!among && <Icon name="session" size={14} />}
				<span className="live-chip-name">{liveSessionsMore(count, among)}</span>
			</button>
			{open && (
				<MenuLayer holder={holder} layer={layer}>
					<MenuList className="line-menu above live-sessions-menu" label={liveSessionsAll}>
						{listed.map((item, at) => {
							const standing = item.report?.standing ?? null;
							const figure = mobile ? null : contextFigure(standing?.context ?? null)?.figure ?? null;
							return (
								<MenuRow
									key={item.id ?? item.poster}
									className="line-menu-row"
									first={at === 0}
									label={standing == null
										? liveSessionOpenName([liveSessionTitle(item.poster, room)])
										: sessionSpoken(item.poster, room, standing)}
									onPick={() => pick(item)}
								>
									<span
										className="live-session-row"
										data-progress={standing?.progress ?? undefined}
										data-asks={standing?.asks === true ? "" : undefined}
										data-dim={standing?.stale === true ? "" : undefined}
										data-unknown={standing == null ? "" : undefined}
									>
										<SessionFace
											standing={standing ?? UNKNOWN}
											poster={item.poster}
											said={standing == null ? null : saidShown(standing)}
										>
											{figure}
										</SessionFace>
									</span>
								</MenuRow>
							);
						})}
					</MenuList>
				</MenuLayer>
			)}
		</div>
	);
}

/** A chip for each agent session in `rows` (as `newestTurns` lists them),
 * those that need the reader first. `conversation` is the conversation's key, `room`
 * its room, or null in a direct message. */
export function SessionChips(
	{ rows, standing, conversation, room, mobile }: {
		rows: string;
		standing?: readonly StandingSession[];
		conversation: string;
		room: string | null;
		mobile: boolean;
	},
) {
	const canPost = useConversationPosting(conversation);
	const [selected, setSelected] = useState<SelectedRecord | null>(null);
	const [recordOpen, setRecordOpen] = useState(false);
	const openFrom = useOpenModal();
	const select = useCallback((opener: HTMLElement, record: SelectedRecord) => {
		openFrom(opener, () => {
			setSelected(record);
			setRecordOpen(true);
		});
	}, [openFrom]);
	const close = useCallback(() => setRecordOpen(false), []);
	const links = useMemo(() => {
		const sources = new Map<string, { poster: string; link: string; word?: string | null }>();
		if (standing != null) {
			for (const row of standing) {
				sources.set(`${row.author}:${row.word}`, { poster: row.nick, link: row.link, word: row.word });
			}
		} else if (rows !== "") {
			for (const row of rows.split("\n")) {
				const [poster, link] = row.split("\t");
				sources.set(poster, { poster, link });
			}
		}
		return sources;
	}, [rows, standing]);
	const posters = useMemo(() => [...links.keys()], [links]);
	// The sessions the reader picked from the menu, newest first, and the one
	// to open as soon as it is reached.
	const [picked, setPicked] = useState<readonly string[]>([]);
	const [opening, setOpening] = useState<{ poster: string; from: HTMLElement } | null>(null);
	const followed = useMemo(() => followedPosters(posters, picked), [posters, picked]);
	const [reports, setReports] = useState<ReadonlyMap<string, SessionReport>>(new Map());
	const report = useCallback((poster: string, next: SessionReport | null) =>
		setReports((was) => {
			const held = was.get(poster);
			if (
				next == null ? held == null : held != null && held.link === next.link && held.open === next.open &&
					sameStanding(held.standing, next.standing)
			) {
				return was;
			}
			const changed = new Map(was);
			if (next == null) changed.delete(poster);
			else changed.set(poster, next);
			return changed;
		}), []);
	const opened = useCallback(() => setOpening(null), []);
	// A standing word can name a replacement watch in the same refresh.
	// Draw only reports from the link the room currently advertises.
	const standingReport = (poster: string): SessionReport | null => {
		const held = reports.get(poster);
		return held != null && held.link === links.get(poster)?.link ? held : null;
	};
	const chips = followed.flatMap((poster) => {
		const held = standingReport(poster);
		return held == null ? [] : [{ id: poster, poster: links.get(poster)?.poster ?? poster, report: held }];
	}).sort((a, b) => sessionRank(a.report.standing) - sessionRank(b.report.standing));
	const unlisted = posters.filter((poster) => !followed.includes(poster) || standingReport(poster) == null);
	const order = chips.map(({ id }) => id).join("\n");
	const [row, setRow] = useState<HTMLDivElement | null>(null);
	const hidden = useHiddenChips(row, order);
	useChipEntrances(row, conversation, posters, order);
	const lone = chips.length + unlisted.length === 1;
	const more = hidden + unlisted.length;
	const listed: Listed[] = [
		...chips,
		...unlisted.map((id) => ({ id, poster: links.get(id)?.poster ?? id, report: null })),
	];
	const follow = useCallback((poster: string, from: HTMLElement) => {
		setPicked((was) => [poster, ...was.filter((other) => other !== poster)]);
		setOpening({ poster, from });
	}, []);
	let drawn: ReactNode = null;
	if (listed.length > 0) {
		drawn = (
			<div className="live-sessions" role="group" aria-label={liveSessionsLabel}>
				<div className="live-sessions-row" ref={setRow}>
					{chips.map(({ id, poster, report: held }) => (
						<SessionChipView
							key={id}
							poster={poster}
							room={room}
							standing={held.standing}
							mobile={mobile}
							brief={!lone}
							onOpen={held.open}
						/>
					))}
				</div>
				{more > 0 && (
					<MoreSessions
						count={more}
						among={chips.length > hidden}
						asks={chips.slice(chips.length - hidden).some(({ report: held }) => held.standing.asks)}
						listed={listed}
						room={room}
						mobile={mobile}
						onFollow={follow}
					/>
				)}
			</div>
		);
	}
	return (
		<>
			{drawn}
			{selected != null && (
				<SelectedSession
					key={keyOf(selected.whole)}
					record={selected}
					conversation={conversation}
					open={recordOpen}
					close={close}
				/>
			)}
			{followed.map((poster) => (
				<SessionChip
					key={poster}
					id={poster}
					poster={links.get(poster)?.poster ?? poster}
					link={links.get(poster)?.link ?? ""}
					word={links.get(poster)?.word}
					conversation={conversation}
					canPost={canPost}
					opening={opening?.poster === poster ? opening.from : null}
					opened={opened}
					report={report}
					select={select}
				/>
			))}
		</>
	);
}
