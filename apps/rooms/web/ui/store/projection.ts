// The one place a page's presentation state lives.
//
// Everything the interface shows is a field here, and everything that changes it
// is a verb here. That is the whole rule, and it is worth stating because the
// alternative is what a browser makes easy: keeping half the truth in the DOM
// (is that class on the container? is that button disabled?) and the other half
// in module variables, then writing a third body of code whose only job is to
// keep the two agreeing. Reading a class back to decide what a control should
// announce is that code, and there is none of it here.
//
// A `RoomsPage` owns one `PageProjection`. Two pages in one isolate do not share
// drafts, conversations, rosters, histories, or unreads. The projection knows
// nothing about React and nothing about the wire. `hooks.ts` subscribes the
// components to the page's instance, and the session projection drives it from the CapTP side
// without importing a single view.

import type { UseView } from "../session/managed/model.ts";
import { DEFAULT_ROOMS_VIEW_STATE, type RoomsSettingsTab, type Theme } from "../../../lib/view_state.ts";
import type { Act, Edits, Remembered } from "../intent.ts";
import type { DraftPreview } from "../link_preview.ts";
import { createStore, type StoreApi } from "zustand/vanilla";
import type { ArchiveShareView, ArchiveTargetView } from "../archive_model.ts";
import type { AttachmentView, Conv, Invitation, Item, Standing, Unread } from "../conversation.ts";
import type { DiagnosticRow, ListenerRow } from "../../../lib/room/client.ts";
import type { DirId, DirView } from "../directory.ts";
import type {
	IrcGatewayState,
	OperatorForgetReceipt,
	OpsHeld,
	PeeringState,
	RoomsOperatorState,
	TracePublishState,
	TroubleRow,
} from "../ops/capabilities.ts";
import type { OperationsCapability } from "../application_data.ts";
import type { MemberRef } from "../member_ref.ts";
import type { ToastNotice } from "../toast.ts";
import { CopyRecord } from "./copy_record.ts";

// CSS cannot read this number, so the stylesheets' layout queries repeat it, and
// their wide layout queries sit one pixel above. `source-check` refuses a Rooms
// stylesheet width query a few pixels from it that does not match. This query
// decides which layout's field a control writes.
const mobileQuery = matchMedia("(max-width: 820px)");

/** Whether the page is laid out for a phone now. The state's `mobile` says
 * the same once the page has drawn the change. */
export function phoneLayout(): boolean {
	return mobileQuery.matches;
}

/** How a browser's registration at its Rooms server's relay stands. */
export type RelayReach = "connecting" | "reached" | { away: string };
/** Whether the registration closed, as opposed to open or still opening. */
export function relayAway(relay: RelayReach | null): relay is { away: string } {
	return relay != null && typeof relay === "object";
}

/** The Rooms server this page uses: the one this device chose, else the one
 * that sent the page. */
export interface RoomsServerView {
	/** Its HTTP base, as the server field takes it. */
	readonly base: string;
	/** Whether this device chose it, else the page came from it. */
	readonly chosen: boolean;
	/** The directory it hosts, which a blank address names, or null while none
	 * is known: it is read when the page opens and again when the server is
	 * first reached. */
	readonly directory: string | null;
}

/** A conversation's unsent composer: what is typed, and what is attached.
 *
 * One shape rather than two parallel maps, because they are one thing, what a
 * reader has ready to send here, and two maps would have to be kept in step by
 * every caller that clears one. */
export interface Draft {
	text: string;
	files: readonly File[];
	/** Per-link gesture and effect state. URLs come from the shared Markdown
	 * projection. Identity survives unrelated typing, while stale outcomes can
	 * settle only the exact attempt that started them. */
	previews: readonly DraftPreview[];
	/** The line this draft will change rather than post, when a reader has
	 * pressed the pencil on one of their own.
	 *
	 * Held here rather than left to `/edit`, which changes the most recent line:
	 * pressing the pencil on an older message names *that* one, and a composer
	 * that quietly rewrote a different message would be the worst kind of wrong.
	 * It is a local item id, the same one the withdraw button carries. */
	changing?: number;
	/** The files of the line being changed that the reader is keeping, when the
	 * change is to a file line rather than a plain one. Present only while
	 * changing a line with files: it is what turns the composer into a view of
	 * that line's files, with the new ones in `files` added after them. A × on a
	 * chip drops it from here. Sending refiles the line to exactly this set. */
	keeping?: readonly AttachmentView[];
	/** What the change began from while `changing`: the line's words and how
	 * many of its files it kept, so whether the person changed anything reads
	 * from the draft alone, after the line has left the log too. */
	changedFrom?: { readonly text: string; readonly kept: number };
	/** The files of the message this box saved while it changes a line,
	 * which it shows again once the change ends. */
	savedFiles?: readonly File[];
	/** The files Rooms gave back into this box, by the change they came back
	 * from, which leave with that change's words when the room's copy of it
	 * arrives. */
	returned?: readonly ReturnedFiles[];
}

/** Files the change `operation` gave back into a box. */
export interface ReturnedFiles {
	readonly operation: string;
	readonly files: readonly File[];
}

/** The draft for a conversation, or an empty one. A conversation with nothing
 * typed in it keeps no row, so this is what the common case reads. */
export const NO_DRAFT: Draft = { text: "", files: [], previews: [] };

/** Nobody is composing. Shared so a conversation with no row and a missing
 * key compare equal by identity rather than allocating an empty set per read. */
export const NO_TYPERS: ReadonlySet<string> = new Set();

/** Nobody is in the room yet. Shared so a missing roster and an empty one
 * compare equal by identity rather than allocating a map per read. */
export const NO_MEMBERS: ReadonlyMap<string, Standing> = new Map();

/** The tabs of Help: what Rooms is, how to write a message, and the protocol
 * names for what the reader has been using. A control opens Help on one. */
export type HelpTab = "about" | "writing" | "glossary";

export interface State {
	/** The conversation on screen, or null while the join card is up. */
	activeKey: string | null;
	/** The destination being acquired by the current navigation gesture. */
	navigationTarget: import("../session/managed/openings.ts").AcquisitionTarget | null;
	/** Every conversation this tab has open, keyed as `makeConv` describes.
	 *
	 * This is also the answer to which rooms we are in. A room conversation is
	 * made when the room admits us and forgotten when we leave, so membership has
	 * no separate field to disagree with it, and a tab is in as many rooms at
	 * once as it likes, the way it already holds as many direct lines. The rail's
	 * identity rows subscribe here. History, unread, drafts, typing, and rosters
	 * do not: a line, a keystroke, or a join must not rebuild Settings, overlays,
	 * and directory cards. */
	convs: ReadonlyMap<string, Conv>;
	/** Every directory this tab holds, in the order it opened them.
	 *
	 * Opening a second takes nothing away from the first, so this is a map and not
	 * a field: a room list, a set of reachable peers, and a connection's health
	 * all belong to one directory, and there is no "current" one to read them
	 * from. */
	dirs: ReadonlyMap<DirId, DirView>;
	/** This session's home directory, or null while it has none. A session
	 * chooses it, and the page's served directory is only its default. */
	homeDirectory: DirId | null;
	/** The Rooms server this page uses, or null when it has none. Fixed for the
	 * page's life, since choosing another reloads it. Link previews are fetched
	 * through it, so null is previews off. */
	server: RoomsServerView | null;
	/** Ephemeral notices above the page, newest first. Not a directory's own
	 * standing: that belongs to the directory, is drawn on the rows that are on
	 * it, and stays until that directory says otherwise. */
	toasts: readonly ToastNotice[];
	actionRefusals: ReadonlyMap<string, import("../admission_feedback.ts").ActionRefusal>;
	/** Whether the tab is being looked at, and a count that rises each time it is
	 * returned to. One subscriber writes both. Everything that asks reads here,
	 * so `document.hidden` is read in exactly one place in the tree (`hooks.ts`). */
	visible: boolean;
	returns: number;
	/** Whether the device reports a network. One subscriber writes it, in `hooks.ts`. */
	online: boolean;
	/** Whether the narrow layout is in force. It is state, not a hook's answer,
	 * because the verbs below have to know which layout a control belongs to. */
	mobile: boolean;
	/** What is typed but not yet sent, per conversation, keyed the way `convs` is.
	 *
	 * Here rather than in the composer because the "@" on a message writes to it
	 * and that control is in the log. Keyed rather than single because a reader
	 * with two rooms open switches between them constantly, and a draft the whole
	 * page shares does not stay behind when they do: the half-written sentence
	 * arrives in the next room under that room's name, one press from being posted
	 * to it. Attachments make the same mistake expensive rather than annoying,
	 * because files picked for a room could leave in a direct message.
	 *
	 * A conversation with nothing typed in it holds no row, so this is empty for
	 * the common case, and `forgetConv` drops a row with its conversation: a
	 * draft cannot outlive the thing it was addressed to. */
	drafts: ReadonlyMap<string, Draft>;
	/** Names this window does not show lines from, folded. See `ignore`. */
	ignored: ReadonlySet<string>;
	/** Last composer text successfully submitted in each conversation, including
	 * slash commands that never appear as chat. Forgotten with the conversation. */
	lastSent: ReadonlyMap<string, string>;
	/** Who is composing in each conversation, keyed the way `convs` is.
	 *
	 * Not a field on the conversation: a typing flag is not identity, and putting
	 * it there replaces the conversation on every peer keystroke. Only the
	 * composer draws this, so it is its own map, forgotten with the conversation
	 * the way a draft is. */
	typers: ReadonlyMap<string, ReadonlySet<string>>;
	/** Who is in each room, keyed the way `convs` is.
	 *
	 * Not a field on the conversation: a roster is not identity, and putting it
	 * there replaces the conversation on every join, leave, or away word. The
	 * rail, the member column, and a direct line's away chip subscribe here. The
	 * shell does not. Forgotten with the conversation. */
	members: ReadonlyMap<string, ReadonlyMap<string, Standing>>;
	/** What was said in each conversation, keyed the way `convs` is.
	 *
	 * Not a field on the conversation: a line is not identity, and putting it
	 * there replaces the conversation on every arrival. The log and the viewer
	 * subscribe here. The shell keeps the open conversation's identity. Forgotten
	 * with the conversation. A missing row is an empty log. */
	histories: ReadonlyMap<string, readonly Item[]>;
	/** Unread marks for each conversation, keyed the way `convs` is.
	 *
	 * Not a field on the conversation: a badge is not identity, and putting it
	 * there replaces the conversation on every arrival in a room you are not
	 * looking at. The rail badges and the title total subscribe here. Forgotten
	 * with the conversation. A missing row is caught up. */
	unreads: ReadonlyMap<string, Unread>;
	/** Rooms somebody has offered this tab and it has not answered yet, oldest
	 * first. Empty for almost every reader almost always.
	 *
	 * Rows survive a directory reconnect. For a link offer that is true:
	 * a link is data. A handed offer's reference may have died with the wire
	 * that carried it, and the row stays anyway: taking it up then fails with a
	 * sentence saying the offer is spent, which beats silently deleting a row
	 * whose reference may in fact have survived on its own session. */
	invites: readonly Invitation[];
	/** The act the join card is answering: how the reader got in front of it,
	 * and what that act named. See `intent.ts` for why this is recorded instead
	 * of the fields it decides. */
	reaching: Act;
	/** What the reader has changed by hand, and which act they were answering.
	 * An override made under an older act is not read, so going somewhere else
	 * drops it without anybody clearing anything. */
	edits: Edits;
	/** What this browser did last, offered only where no act has an answer.
	 * Written when a join succeeds, never while one is being typed. The stored
	 * nickname remains checkpoint/reconnect history. The join form gets its
	 * current automatic offer from the connected directory instead. */
	remembered: Remembered;
	theme: Theme;
	notifyOn: boolean;
	/** Where this reader stands everywhere: empty for here, otherwise why they
	 * stepped out. The outermost of the three levels `standingFor` reads.
	 *
	 * Not remembered between visits, deliberately. A reload is a fresh membership
	 * in every room, and coming back to a page that quietly tells everyone you are
	 * away is worse than saying it again. */
	standing: string;
	// ── Chrome ────────────────────────────────────────────────────────────
	// The rail and the roster each mean something different on the two layouts:
	// on a wide screen they are columns you collapse and keep collapsed, on a
	// phone they are a screen and a sheet that any navigation dismisses. Those
	// are two facts with two lifetimes, so they are two fields; each layout reads
	// its own, and each layout's controls write only its own. Nothing has to be
	// re-synced when the window crosses the breakpoint, and crossing it shows the
	// other layout its own last answer rather than a translation of this one's.
	/** Wide layout: is the rooms column shown? */
	railOpen: boolean;
	/** Narrow layout: is the rooms list the screen being shown? */
	listScreen: boolean;
	/** Wide layout: is the member column shown? */
	rosterOpen: boolean;
	/** Narrow layout: is the roster sheet up? */
	rosterSheet: boolean;
	/** Settings dialog: the query-param facts (DM transport, trace URL). */
	settingsOpen: boolean;
	/** Which Settings panel to show when the dialog mounts. */
	settingsTab: RoomsSettingsTab;
	/** The glossary modal, which Settings closes beneath. */
	helpOpen: boolean;
	/** The Help tab on screen, kept across closings the way `settingsTab` is,
	 * and set outright by a control that opens Help on a tab. */
	helpTab: HelpTab;
	/** The bridged channels the IRC gateway last listed, or null while this
	 * tab holds no gateway capability. Same split as its siblings: Rust
	 * holds the reference, this is only what to draw. */
	irc: IrcGatewayState | null;
	/** Room stewardships reported by the held Rooms operator capability. */
	operator: RoomsOperatorState | null;
	operatorForgetReceipt: OperatorForgetReceipt | null;
	/** The directory each held operations capability governs. A Rooms server
	 * mints its capabilities on its directory's own address, so this is read off
	 * the address each was taken from. Absent until a capability is read. */
	opsDirs: Readonly<Partial<Record<OperationsCapability, DirId>>>;
	/** Durable session operations awaiting explicit recovery. Bearer results stay in the session owner. */
	sessionEffects: readonly string[];
	managedAccess: UseView;
	/** Whether the selected archive keeps room and direct-message history. The
	 * Rust archive behind the session owns the bytes. This is only what the
	 * switch draws. */
	keepHistory: boolean;
	/** Where new member-owned history is written. Live archive authority stays
	 * below the store. This is only the connection state Settings draws. */
	archiveTarget: ArchiveTargetView;
	/** Read-only history accounts another member handed this tab. The
	 * references and any lasting link stay below the store. These rows only
	 * draw the read and drop choices. */
	archiveShares: readonly ArchiveShareView[];
	/** The page's bounded trouble journal, newest first; `store/trouble.ts`
	 * owns the ring. */
	trouble: readonly TroubleRow[];
	/** Whether people can reach this browser through its Rooms server's relay:
	 * still finding out, reached, or away with the reason the last attempt
	 * failed. Null when this session does not register here, such as one
	 * attached to a session kept elsewhere. */
	relay: RelayReach | null;
	/** An act waiting on a Rooms server this page has none of. The page asks
	 * for one, and `resume` is the page address the act picks up at after the
	 * reload a new server takes, or null to reload where the page stands.
	 * `lead` is the ask's words for what the act needs a server for. */
	serverAsk: { readonly resume: string | null; readonly lead: string } | null;
	/** Whether the page is joining its served directory as it opens, which is
	 * the one time an empty session is waiting on a directory. */
	openingDirectory: boolean;
	/** Which operations pane is selected while more than one is held. */
	opsPane: OperationsCapability;
	/** Possession projected from canonical custody, independent of loaded rows. */
	opsHeld: OpsHeld;
	/** What the inspect capability last said, or null while this tab holds none.
	 * Holding the live reference is the Rust application's job. This is only what to draw. */
	diagnostics: readonly DiagnosticRow[] | null;
	/** The live listeners the admin capability last reported, or null while
	 * this tab holds none. Same split as `diagnostics`: Rust holds the
	 * reference, this is only what to draw. */
	listeners: readonly ListenerRow[] | null;
	/** The durable rooms this tab has published here while it holds the peering
	 * capability, or null while it holds none. Same split again: Rust holds
	 * the authority and each publication's lease, this is only what to draw. */
	peering: PeeringState | null;
	/** Where this session publishes its own trace while it holds the trace
	 * capability, or null while it holds none. A local tab owns the publisher.
	 * A shared session projects the durable one. This is only what to draw. */
	trace: TracePublishState | null;
	/** The directory whose card is open, or null. */
	aboutDir: DirId | null;
	/** Whether that card opened already asking to leave the directory. */
	aboutDirLeave: boolean;
	/** The person whose card is open, or null. */
	aboutMember: MemberRef | null;
	/** The rest of a long refusal, while its card is up. */
	errorDetail: { title: string; text: string } | null;
	/** Whether opening this browser's saved session found it in a form this
	 * version can't read. Only deleting this browser's data clears it, and that
	 * reloads the page. */
	savedSessionUnreadable: boolean;
	/** Whether the card about the conversation on screen is up. */
	aboutConv: boolean;
	/** Whether that card opened already asking to leave the conversation. */
	aboutConvLeave: boolean;
	/** Which room-specific surface asked to open that card. Ordinary title and
	 * /details routes use About. The reader's roster row opens the bridge
	 * identity tab directly. */
	aboutConvPane: "about" | "bridge" | "capabilities";
	/** Changes for every request to open the conversation card, including a
	 * repeated request for the same pane while its retained dialog still exists. */
	aboutConvRequest: number;
	/** The posted file being viewed full-screen, named by the line that carries
	 * it rather than copied out of it. The viewer draws from the line, so
	 * bytes that arrive while it is open reach it without a second copy of the
	 * same fact going stale behind them. */
	viewing: { key: string; id: number } | null;
}

/** A fresh empty projection. Each page starts from its own maps and document
 * facts, so two pages cannot share an empty conversation map by identity. */
export function initialState(): State {
	return {
		activeKey: null,
		navigationTarget: null,
		standing: "",
		invites: [],
		convs: new Map(),
		dirs: new Map(),
		homeDirectory: null,
		server: null,
		toasts: [],
		actionRefusals: new Map(),
		visible: true,
		returns: 0,
		online: true,
		mobile: mobileQuery.matches,
		drafts: new Map(),
		lastSent: new Map(),
		typers: new Map(),
		members: new Map(),
		histories: new Map(),
		unreads: new Map(),
		ignored: new Set(),
		// The page opening is this browser reopening what it had, and it names
		// nothing: every field falls through to what was remembered, which is the
		// cold open a returning reader expects. The first act a reader files
		// supersedes it.
		reaching: { source: "restore", seq: 0 },
		edits: { seq: 0 },
		...DEFAULT_ROOMS_VIEW_STATE,
		// Syrup by default. The dark face is the product's own, not a
		// concession to a desktop setting, so a reader who has never
		// touched the switch gets it and the stylesheet agrees with this
		// line before the bundle has run. Light is one press away and it
		// is remembered.
		listScreen: false,
		rosterSheet: false,
		settingsOpen: false,
		// The panel selections survive a reload: a reader working the
		// Holdings toggles or one operations pane lands back where they were.
		helpOpen: false,
		helpTab: "about",
		keepHistory: true,
		archiveTarget: { kind: "owned", status: "idle", error: "" },
		archiveShares: [],
		irc: null,
		operator: null,
		operatorForgetReceipt: null,
		opsDirs: {},
		sessionEffects: [],
		managedAccess: { status: "outOfScope" },
		trouble: [],
		relay: null,
		serverAsk: null,
		openingDirectory: false,
		diagnostics: null,
		opsHeld: { listeners: false, diagnostics: false, irc: false, operator: false, peering: false, trace: false },
		listeners: null,
		peering: null,
		trace: null,
		aboutDir: null,
		aboutDirLeave: false,
		aboutMember: null,
		errorDetail: null,
		savedSessionUnreadable: false,
		aboutConv: false,
		aboutConvLeave: false,
		aboutConvPane: "about",
		aboutConvRequest: 0,
		viewing: null,
	};
}

type LineRecorder = (conv: Conv, item: Item, change?: "withdrawn" | "edited") => void;

/** One page's non-authoritative presentation. Domain verbs take this instance;
 * React observes `api` through the page's provider. */
export class PageProjection {
	readonly api: StoreApi<State>;
	readonly #abort = new AbortController();
	#nextItemId = 0;
	#nextToastId = 1;
	#introductions = 0;
	#heldRooms = 0;
	#lettingGo: ((key: string, gone: readonly Item[]) => void) | null = null;
	#lineRecorder: LineRecorder | null = null;
	#detaching: ((slot: string, words: string) => void) | null = null;
	/** The changes whose room copy reached the page, by conversation. */
	readonly #copies = new CopyRecord();

	constructor() {
		this.api = createStore<State>()(() => initialState());
		const { signal } = this.#abort;
		// The layout is a query, not a document, and the store's own verbs depend
		// on it: which field "show the rooms list" writes is decided here. Whether
		// the tab is being *looked at* is a document fact, so `hooks.ts` subscribes
		// to that one and reports it through `noteVisibility`.
		mobileQuery.addEventListener("change", (e) => {
			this.set({ mobile: e.matches });
		}, { signal });
	}

	/** Stop mirroring layout queries. A page that outlives the tab does not call
	 * this. Tests that construct many projections do. */
	dispose(): void {
		this.#abort.abort();
	}

	/** The current state.
	 *
	 * Read-only all the way down, so "never write through it" is a thing the
	 * compiler refuses rather than a rule a reader has to keep. Every write
	 * already copies before it mutates. This is what stops the next one from
	 * forgetting, and it is the whole of the one-authority claim above. */
	get(): Readonly<State> {
		return this.api.getState();
	}

	/** Replace the named fields and tell every reader. The object identity
	 * changes on every write, which is how React knows to look again. */
	set(patch: Partial<State>): void {
		this.api.setState(patch);
	}

	subscribe(listener: () => void): () => void {
		return this.api.subscribe(listener);
	}

	/** Empty presentation and presentation counters. Recorder and line-drop
	 * wiring stay: those are I/O seats, not snapshot fields. */
	reset(): void {
		this.#nextItemId = 0;
		this.#nextToastId = 1;
		this.#introductions = 0;
		this.#heldRooms = 0;
		this.api.setState(initialState(), true);
	}

	/** Report whether the tab is being looked at.
	 *
	 * The count rises on the change to visible, not on every report, so telling
	 * the projection what it already believes is free, and construction can
	 * sync the real value without it reading as a return. */
	noteVisibility(visible: boolean): void {
		const state = this.get();
		if (state.visible === visible) return;
		this.set({ visible, returns: visible ? state.returns + 1 : state.returns });
	}

	/** The page was restored from the browser's back-forward cache, which
	 * counts as a return though the tab never reported being hidden. */
	noteReturn(): void {
		this.set({ returns: this.get().returns + 1 });
	}

	/** Report whether the device has a network. */
	noteOnline(online: boolean): void {
		if (this.get().online !== online) this.set({ online });
	}

	/** Hear about lines this tab is giving up.
	 *
	 * A line carries things the projection knows nothing about: the URL a
	 * picture is drawn from, the capability its bytes come from, the reference
	 * that governs one of our own. The projection knows when a line stops being
	 * drawn and nothing about what it was holding. The data layer knows the
	 * opposite, so it listens here.
	 *
	 * Lines leave three ways and only two of them are the log's doing: the
	 * scrollback passing its far end, a reader emptying a conversation, and a
	 * conversation being forgotten outright. */
	onLinesDropped(hook: (key: string, gone: readonly Item[]) => void): () => void {
		this.#lettingGo = hook;
		return () => {
			if (this.#lettingGo === hook) this.#lettingGo = null;
		};
	}

	/** Give `gone` up, from whichever of those three ways it was. */
	letLinesGo(key: string, gone: readonly Item[]): void {
		if (gone.length > 0) this.#lettingGo?.(key, gone);
	}

	/** Hear about edits whose line left the log, whose words now stand alone
	 * in the box at `slot`. The session that keeps the box's message places
	 * them beside it. With no listener the box keeps the words as they are. */
	onDraftDetached(hook: (slot: string, words: string) => void): () => void {
		this.#detaching = hook;
		return () => {
			if (this.#detaching === hook) this.#detaching = null;
		};
	}

	/** The edit in the box at `slot` lost its line, leaving `words`. */
	draftDetached(slot: string, words: string): void {
		this.#detaching?.(slot, words);
	}

	/** A line carrying the change `operation` arrived in the conversation
	 * `key`: it is that change's copy, so the change went through. */
	noteCopy(key: string, operation: string): void {
		this.#copies.note(key, operation);
	}

	/** Whether the room's copy of the change `operation` reached the page. */
	holdsCopy(operation: string): boolean {
		return this.#copies.holds(operation);
	}

	setLineRecorder(fn: LineRecorder | null): void {
		this.#lineRecorder = fn;
	}

	recordLine(conv: Conv, item: Item, change?: "withdrawn" | "edited"): void {
		this.#lineRecorder?.(conv, item, change);
	}

	allocItemId(): number {
		return this.#nextItemId++;
	}

	allocToastId(): number {
		return this.#nextToastId++;
	}

	nextIntroduction(): number {
		this.#introductions += 1;
		return this.#introductions;
	}

	nextHeldRoom(): string {
		this.#heldRooms += 1;
		return "held:" + this.#heldRooms;
	}
}

/** Projection the page shell reads. Drafts, last-sent recall, typing flags,
 * rosters, history, unread, handed shares, and the conversation map stay out so a keystroke,
 * a join, or a line does not rebuild Settings, overlays, and directory cards. */
export function appShellState({
	actionRefusals: _actionRefusals,
	drafts: _drafts,
	lastSent: _lastSent,
	typers: _typers,
	members: _members,
	histories: _histories,
	unreads: _unreads,
	convs: _convs,
	...state
}: State): Omit<
	State,
	"actionRefusals" | "drafts" | "lastSent" | "typers" | "members" | "histories" | "unreads" | "convs"
> {
	return state;
}

/** The conversation on screen. Identity is preserved when history is replaced. */
export function activeConvOf(state: Pick<State, "activeKey" | "convs">): Conv | null {
	return state.activeKey == null ? null : state.convs.get(state.activeKey) ?? null;
}

/** Unread lines across every conversation, for the title and the rail toggle. */
export function unreadTotal(state: Pick<State, "unreads">): number {
	let total = 0;
	for (const unread of state.unreads.values()) {
		if (unread.kind === "unread") total += unread.count;
	}
	return total;
}
