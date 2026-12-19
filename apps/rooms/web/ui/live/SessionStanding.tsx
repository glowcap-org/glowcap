// How an agent session stands, and the two places it is drawn: its chip in
// the row beside a conversation's send, and its row in the menu of every
// session behind the count at that row's end (`SessionChips.tsx`). The chip
// and its row say the same things the same way: the session's mark, its
// bot's name, how its newest turn stands, and how full its context is.
import type { ThreadContext } from "../../../lib/live/thread.ts";
import {
	liveBotStatusWords,
	liveContextUsed,
	liveOpenName,
	liveProgressWords,
	liveSessionsMoreName,
	liveSessionTitle,
} from "../../../lib/text/live.ts";
import { liveSessionSetup } from "../../../lib/text/live_opened.ts";
import {
	liveSessionAnswerName,
	liveSessionOpenName,
	liveSessionsAll,
	liveSessionsMore,
} from "../../../lib/text/session_chips.ts";
import { Icon } from "../icons.tsx";
import { MenuLayer, MenuList, MenuRow, useMenu } from "../Menu.tsx";
import { LiveChip, LiveChipFace } from "./LiveChip.tsx";
import { ProgressMark } from "./Marks.tsx";
import { contextFigure, contextPercent } from "./thread/context.ts";

/** How a session stands, as its chip draws it. `progress` is null while the
 * session is ready for its next ask. `said` names the step at work or the
 * request it waits on. `asks` marks a request this reader can answer, and
 * `waitsOn` says whom a waiting turn waits for. `stale` marks the last state
 * known of a turn whose follow stopped, which the chip draws dimmed, and
 * `lost` a session that lost contact, which the room draws no chip for and
 * the menu lists as lost. */
export interface SessionStanding {
	readonly progress: "working" | "waiting" | null;
	readonly stale?: boolean;
	readonly lost?: boolean;
	/** The reader must prepare this direct-message session before asking it. */
	readonly setup?: boolean;
	readonly said: string | null;
	readonly asks: boolean;
	readonly context: ThreadContext | null;
	readonly waitsOn?: string;
}

/** The chip for `poster`'s session in `room` (null in a direct message). A
 * phone draws the mark and name alone, and so does a chip among others when
 * `brief`. The accessible name keeps the rest. */
export function SessionChipView(
	{ poster, room, standing, mobile, brief = false, opensRecord = false, onOpen }: {
		poster: string;
		room: string | null;
		standing: SessionStanding;
		mobile: boolean;
		brief?: boolean;
		opensRecord?: boolean;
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
			setup={standing.setup === true}
			label={sessionSpoken(poster, room, standing, opensRecord)}
			onOpen={onOpen}
		>
			<SessionFace
				standing={standing}
				poster={poster}
				said={standing.setup ? liveSessionSetup : mobile || brief ? null : saidShown(standing)}
			>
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
function sessionSpoken(poster: string, room: string | null, standing: SessionStanding, opensRecord = false): string {
	const { progress, said, context } = standing;
	const percent = context == null ? null : contextPercent(context);
	const parts = [
		liveSessionTitle(poster, room),
		...(standing.setup ? [liveSessionSetup] : []),
		...(progress == null
			? []
			: [progress === "waiting" ? standing.waitsOn ?? liveProgressWords.waiting : liveProgressWords[progress]]),
		...(said == null || (progress != null && said === liveProgressWords[progress]) ? [] : [said]),
		...(percent == null ? [] : [liveContextUsed(percent)]),
	];
	if (standing.asks) return liveSessionAnswerName(parts);
	return opensRecord ? liveOpenName(parts.join(", ")) : liveSessionOpenName(parts);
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

/** What a followed session says up to the row: how it stands, and how to open it. */
export interface SessionReport {
	readonly link: string;
	readonly standing: SessionStanding;
	readonly open: (opener: HTMLElement) => void;
}

export function sameStanding(a: SessionStanding, b: SessionStanding): boolean {
	return a.progress === b.progress && a.said === b.said && a.asks === b.asks && a.waitsOn === b.waitsOn &&
		a.stale === b.stale && a.lost === b.lost && a.setup === b.setup &&
		a.context?.used === b.context?.used && a.context?.size === b.context?.size;
}

/** How a session the page does not follow yet is drawn: by name alone. */
const UNKNOWN: SessionStanding = { progress: null, said: null, asks: false, context: null };

/** How a followed session that lost contact stands: in the menu, by its name
 * and that it lost contact, apart from one the page never followed. */
export const LOST: SessionStanding = {
	progress: null,
	said: liveBotStatusWords.lost,
	asks: false,
	context: null,
	lost: true,
};

/** The name a menu row says for a session, followed (`standing`) or not. */
export function sessionRowName(poster: string, room: string | null, standing: SessionStanding | null): string {
	return standing == null
		? liveSessionOpenName([liveSessionTitle(poster, room)])
		: sessionSpoken(poster, room, standing);
}

/** What a menu row draws of a session, followed (`standing`) or not. */
export function SessionRowFace(
	{ poster, standing, mobile }: { poster: string; standing: SessionStanding | null; mobile: boolean },
) {
	const figure = mobile ? null : contextFigure(standing?.context ?? null)?.figure ?? null;
	return (
		<span
			className="live-session-row"
			data-progress={standing?.progress ?? undefined}
			data-asks={standing?.asks === true ? "" : undefined}
			data-dim={standing?.stale === true ? "" : undefined}
			data-unknown={standing == null ? "" : undefined}
		>
			<SessionFace
				standing={standing ?? UNKNOWN}
				poster={poster}
				said={standing == null ? null : saidShown(standing)}
			>
				{figure}
			</SessionFace>
		</span>
	);
}

export interface Listed {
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
							return (
								<MenuRow
									key={item.id ?? item.poster}
									className="line-menu-row"
									first={at === 0}
									label={sessionRowName(item.poster, room, standing)}
									onPick={() => pick(item)}
								>
									<SessionRowFace poster={item.poster} standing={standing} mobile={mobile} />
								</MenuRow>
							);
						})}
					</MenuList>
				</MenuLayer>
			)}
		</div>
	);
}
