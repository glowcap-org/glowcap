// A headless owner for drafts that an action would abandon.
//
// Forms own their values and save flows. This boundary owns only the question
// shared by closing a modal, leaving a page, or starting an action that reloads:
// are there local changes outside the flow being committed, and if so has the
// reader chosen to discard them? The registry belongs to one React provider.
// Nothing is process-global, and a non-modal surface can render its own prompt
// over the same context.

import { invariant } from "../../../lib/invariant.ts";
import { discardChangesTitle } from "../../../lib/text/controls.ts";
import {
	unsavedDiscard,
	unsavedKeep,
	unsavedLead,
	unsavedPageLead,
	unsavedSavingLead,
} from "../../../lib/text/page.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import {
	createContext,
	type ReactNode,
	useCallback,
	useContext,
	useEffect,
	useEffectEvent,
	useLayoutEffect,
	useMemo,
	useRef,
	useState,
} from "react";
import { SurfaceShown, withCleanup } from "./async_action.ts";
import { Button } from "../controls/Button.tsx";
import { ModalHead } from "../controls/ModalHead.tsx";
import { useHeldModal, useModalDialog } from "./modal.ts";
import { Said } from "../controls/Said.tsx";
import { coveringReload } from "../browser/opening_screen.ts";
import { reloadLosesWork } from "../state/view/build_reload.ts";
import { useRoomsStore } from "../state/use_state.ts";
import { useSession } from "../session/context.tsx";
import { ModalCard } from "../controls/ModalCard.tsx";
import type { UnsavedForms } from "../state/view/unsaved_forms.ts";

/** Whether what is drawn here goes when the page moves to another address: the
 * content area, and the card about the open conversation. A change group under
 * it is asked about before that move. */
export const GoesWithPage = createContext(false);

/** How to select the tab this is drawn on, while another tab shows. */
export const HiddenTab = createContext<(() => void) | null>(null);

interface ChangeGroup {
	/** What a request names the form by. Null for one that closes with no card,
	 * which only a move of the page it goes with asks about. */
	readonly name: string | null;
	/** Whether moving the page drops the form (`GoesWithPage`). */
	readonly onPage: boolean;
	dirty(): boolean;
	/** Drop what is typed. A save in flight runs on without the form, which
	 * leaves a refusal of it to a notice. */
	discard(): void | Promise<void>;
	/** A commit already in flight. A conflicting action waits for it, then
	 * re-evaluates dirtiness instead of asking to discard work being saved. One
	 * that settles to true was refused, and the action is dropped, so the form
	 * stays to say why. */
	settling?(): Promise<unknown> | null;
	/** What the question says is lost when this form's changes are the only ones,
	 * for a form that can be out of sight. */
	readonly lead?: string;
	/** Show what is typed, once the reader has chosen to keep it. For a form that
	 * holds it while closed. */
	reveal?(): void;
	/** How to bring back the tab the form is on, or null while that one shows. */
	show?(): (() => void) | null;
}

interface ChangeGroupInput extends Pick<ChangeGroup, "discard" | "settling" | "reveal" | "lead"> {
	readonly dirty: boolean;
	/** Selects the tab the form is on, for one held above its tab. Null while
	 * that tab shows. */
	readonly onShow?: (() => void) | null;
}

export interface CommitmentSelection {
	/** Guard only these groups. Omitted means every one the act drops. */
	readonly only?: readonly string[];
	/** The act moves the page, which drops the forms that go with it. With
	 * "everything" it closes the open card or Settings as well. Omitted, the
	 * page stays, and so do the forms on it that belong to no card. */
	readonly leaving?: "page" | "everything";
	/** A save flow excludes the draft it is about to commit. */
	readonly except?: readonly string[];
	/** Page-only work this action would discard when it unloads the document.
	 * With it, any other unsaved form is asked about too, since the reload takes
	 * that as well. */
	readonly losesOnReload?: () => boolean;
	/** The act the reader already answered a question for (`useConfirmedAct`).
	 * While it waits on a save, no later request takes its place. */
	readonly act?: symbol;
}

interface PendingCommitment {
	readonly proceed: () => void | Promise<void>;
	readonly selection: CommitmentSelection;
	/** Set while it waits on a save in flight: when the reader first asked, and
	 * whether the question is up over that wait. */
	readonly waiting?: { readonly since: number; readonly asked: boolean };
}

/** How long a request to leave waits quietly on a save. After that it puts the
 * question, since a save sent over a lost connection can wait as long as the
 * connection does. With nothing typed there is nothing to ask, and the request
 * goes on without the save. */
const QUIET_WAIT_MS = 1000;

interface CommitmentBoundary {
	readonly pending: boolean;
	readonly busy: boolean;
	readonly error: string;
	/** What the question says would be lost. */
	readonly lead: string;
	/** Whether a form holds unsaved text that unloading the page would drop. */
	readonly unsaved: () => boolean;
	/** Whether the page is unloading for an action already answered for. */
	readonly unloading: () => boolean;
	register(token: symbol, group: ChangeGroup): void;
	unregister(token: symbol): void;
	/** Say whether the form `token` names holds unsaved changes. */
	readonly mark: UnsavedForms["mark"];
	request(proceed: () => void | Promise<void>, selection?: CommitmentSelection): void;
	/** Take back the request to do `proceed`, with its question, once there is
	 * nothing left for it to do. An answer already being acted on goes on. */
	recall(proceed: () => void | Promise<void>): void;
	/** Whether a request over these forms would ask or wait before it runs. */
	holds(selection: CommitmentSelection): boolean;
	/** The confirmed act waiting on a save in flight, if any. */
	readonly waitingAct: symbol | null;
	/** Take back `act` while it still waits. */
	withdraw(act: symbol): void;
	keep(): void;
	discard(): Promise<void>;
}

const CommitmentContext = createContext<CommitmentBoundary | null>(null);

function selectedGroups(
	groups: ReadonlyMap<symbol, ChangeGroup>,
	{ leaving, only, except }: CommitmentSelection,
): ChangeGroup[] {
	return [...groups.values()].filter(({ name, onPage }) => {
		if (name === null) return leaving != null && onPage && only == null;
		if (leaving === "page" && !onPage) return false;
		return only?.includes(name) !== false && except?.includes(name) !== true;
	});
}

async function discardChanges(groups: readonly ChangeGroup[], leftBehind: WeakSet<Promise<unknown>>) {
	for (const group of groups) {
		if (!group.dirty()) continue;
		const save = group.settling?.();
		await group.discard();
		if (save != null) leftBehind.add(save);
	}
}

export function CommitmentProvider({ unsavedForms, children }: { unsavedForms: UnsavedForms; children?: ReactNode }) {
	const groups = useRef(new Map<symbol, ChangeGroup>());
	const pendingRef = useRef<PendingCommitment | null>(null);
	/** Saves and acts left to run on without their form. None holds a later
	 * request. */
	const leftBehind = useRef(new WeakSet<Promise<unknown>>());
	const allowUnload = useRef(false);
	const [pending, setPending] = useState<PendingCommitment | null>(null);
	const [waitingAct, setWaitingAct] = useState<symbol | null>(null);
	const [busy, setBusy] = useState(false);
	const [error, setError] = useState("");
	const [lead, setLead] = useState(unsavedLead);
	// A menu opens in the top dialog, so it waits for the question's to close.
	const revealing = useRef<readonly ChangeGroup[]>([]);
	const tabStays = useRef(false);
	useLayoutEffect(() => {
		if (pending !== null) return;
		const kept = revealing.current.filter((group) => group.dirty());
		revealing.current = [];
		// The reader stays with words already in view, and with an act they chose
		// not to go on with, which is on the tab they pressed it on.
		const shows = kept.map((group) => group.show?.() ?? null);
		if (!tabStays.current && shows.every((show) => show !== null)) shows[0]?.();
		for (const group of kept) group.reveal?.();
	}, [pending]);
	const register = useCallback((token: symbol, group: ChangeGroup) => void groups.current.set(token, group), []);
	const unregister = useCallback((token: symbol) => void groups.current.delete(token), []);

	/** End the request that stands, with its question. */
	const drop = () => {
		pendingRef.current = null;
		setWaitingAct(null);
		setPending(null);
	};
	const savesOf = (selected: ReturnType<typeof selectedGroups>) =>
		selected.flatMap((group) => group.settling?.() ?? []).filter((save) => !leftBehind.current.has(save));
	/** What the question says goes. A reload takes every form on the page, one
	 * outside the request included. */
	const leadOf = useCallback((selection: CommitmentSelection): string => {
		const reload = selection.losesOnReload != null;
		const lost = (reload ? [...groups.current.values()] : selectedGroups(groups.current, selection))
			.filter((group) => group.dirty());
		const all = !reload || lost.length === unsavedForms.countBut(selection.except ?? []);
		const lead = lost[0]?.lead;
		return all && lead !== undefined && lost.every((group) => group.lead === lead) ? lead : unsavedLead;
	}, [unsavedForms]);
	const run = async ({ proceed, selection }: Pick<PendingCommitment, "proceed" | "selection">): Promise<void> => {
		// Only a reload the reader answered for leaves the page unasked.
		allowUnload.current = selection.losesOnReload != null;
		return await withCleanup(proceed, () => {
			// A committed reload has already covered the page. Clearing the flag
			// here runs as a microtask before the browser unloads, and would let a
			// still-dirty form cancel the reload, leaving the cover up forever.
			if (!coveringReload()) allowUnload.current = false;
		});
	};
	const boundary = useMemo<CommitmentBoundary>(() => {
		const ask: CommitmentBoundary["request"] = (proceed, selection = {}) => {
			// A request still waiting on a save gives way to the one asked for
			// last, unless the reader has confirmed it or is being asked.
			const held = pendingRef.current;
			if (held !== null && (held.waiting == null || held.waiting.asked || held.selection.act != null)) return;
			pendingRef.current = null;
			const selected = selectedGroups(groups.current, selection);
			const settling = savesOf(selected);
			const typed = selected.some((group) => group.dirty());
			if (settling.length > 0) {
				const since = held?.waiting?.since ?? performance.now();
				let waiting = { proceed, selection, waiting: { since, asked: false } };
				pendingRef.current = waiting;
				setWaitingAct(selection.act ?? null);
				const over = (refused: boolean) => {
					if (pendingRef.current !== waiting) return;
					drop();
					if (!refused) ask(proceed, selection);
				};
				// An act the reader confirmed waits for as long as it takes, and so does
				// a reload over nothing typed.
				const patience = selection.act != null || (!typed && selection.losesOnReload != null)
					? undefined
					: setTimeout(() => {
						if (pendingRef.current !== waiting) return;
						if (typed) {
							waiting = { ...waiting, waiting: { since, asked: true } };
							pendingRef.current = waiting;
							setError("");
							setLead(unsavedSavingLead);
							setPending(waiting);
							return;
						}
						for (const save of settling) leftBehind.current.add(save);
						over(false);
					}, since + QUIET_WAIT_MS - performance.now());
				void Promise.allSettled(settling).then((settled) => {
					clearTimeout(patience);
					over(settled.some((save) => save.status === "fulfilled" && save.value === true));
				});
				return;
			}
			const request = { proceed, selection };
			const edited = typed ||
				(selection.losesOnReload != null && unsavedForms.countBut(selection.except ?? []) > 0);
			if (!edited && selection.losesOnReload?.() !== true) {
				void run(request);
				return;
			}
			pendingRef.current = request;
			setError("");
			setLead(edited ? leadOf(selection) : unsavedPageLead);
			setPending(request);
		};
		return {
			pending: pending !== null,
			busy,
			error,
			lead,
			unsaved: () => unsavedForms.any,
			unloading: () => allowUnload.current || coveringReload(),
			register,
			unregister,
			mark: unsavedForms.mark,
			request: ask,
			holds: (selection) => {
				const selected = selectedGroups(groups.current, selection);
				return selected.some((group) => group.dirty()) || savesOf(selected).length > 0;
			},
			waitingAct,
			withdraw: (act) => {
				if (!pendingRef.current?.waiting || pendingRef.current.selection.act !== act) return;
				drop();
			},
			recall: (proceed) => {
				if (busy || pendingRef.current?.proceed !== proceed) return;
				drop();
			},
			keep: () => {
				if (busy) return;
				const kept = pendingRef.current;
				setError("");
				drop();
				if (kept === null) return;
				const { act, except, losesOnReload } = kept.selection;
				tabStays.current = act != null || except != null || losesOnReload != null;
				revealing.current = selectedGroups(groups.current, kept.selection);
			},
			discard: async () => {
				const asked = pendingRef.current;
				if (asked == null || busy) return;
				// Answered, it no longer goes by how a save it waited on ends.
				const request = { proceed: asked.proceed, selection: asked.selection };
				pendingRef.current = request;
				setBusy(true);
				setError("");
				try {
					await discardChanges(selectedGroups(groups.current, request.selection), leftBehind.current);
				} catch (cause) {
					setBusy(false);
					setError(refusalText(cause));
					return;
				}
				setBusy(false);
				// The question is answered once the changes are gone. What it held
				// back can take as long as it likes, and another may be asked meanwhile.
				drop();
				await run(request);
			},
		};
	}, [busy, error, lead, leadOf, pending, waitingAct, register, unregister, unsavedForms]);

	return <CommitmentContext.Provider value={boundary}>{children}</CommitmentContext.Provider>;
}

export function useCommitments(): CommitmentBoundary {
	const boundary = useContext(CommitmentContext);
	invariant(boundary != null, "a change commitment was requested outside its provider");
	return boundary;
}

/** Move the page, asking first about the forms that go with it. For a control
 * whose act changes what is open before the address follows, so it asks before
 * anything has moved. One on a card or in Settings closes that as well, so it
 * leaves "everything". With no provider there is nobody to ask. */
export function useLeavePage(leaving: "page" | "everything" = "page"): (move: () => void | Promise<void>) => void {
	const boundary = useContext(CommitmentContext);
	return useCallback(
		(move: () => void | Promise<void>) => boundary == null ? void move() : boundary.request(move, { leaving }),
		[boundary, leaving],
	);
}

/** Whether moving the page would ask about its forms, or wait for one. */
export function usePageHolds(): () => boolean {
	const boundary = useContext(CommitmentContext);
	return () => boundary?.holds({ leaving: "page" }) === true;
}

/** An act the reader confirms before it is requested, such as leaving a room.
 * Pass `act` with the request. While a save in flight holds it, `waiting` says
 * so for the question to show, and answering the question the other way
 * withdraws it. It goes with the question if that leaves the page. */
export function useConfirmedAct(): { readonly act: symbol; readonly waiting: boolean; withdraw(): void } {
	const { waitingAct, withdraw } = useCommitments();
	const [act] = useState(() => Symbol("act"));
	const onLeave = useEffectEvent(() => withdraw(act));
	useEffect(() => () => onLeave(), []);
	return { act, waiting: waitingAct === act, withdraw: () => withdraw(act) };
}

/** Bridge an async form commit to the first React layout that contains its
 * result. A close/navigation request arriving in that gap waits, then asks the
 * form's current dirty state. It cannot prompt about values the successful
 * commit has already reset. `finish(true)` says the form is showing a refusal,
 * which keeps it open. On a hidden surface nobody sees one, so the request goes
 * on and the refusal is left to a notice. The first finish answers. Instance-owned by the form
 * using it. */
export function useCommitSettling(): {
	begin(): void;
	finish(refused?: boolean): void;
	current(): Promise<boolean> | null;
} {
	const barrier = useRef<PromiseWithResolvers<boolean> | null>(null);
	const finished = useRef<{ refused: boolean } | null>(null);
	const [, scheduleLayout] = useState(0);
	const surface = useContext(SurfaceShown);
	const shown = useRef(surface);
	const begin = useCallback(() => {
		if (barrier.current != null) return;
		barrier.current = Promise.withResolvers<boolean>();
		finished.current = null;
	}, []);
	const finish = useCallback((refused = false) => {
		if (barrier.current == null || finished.current != null) return;
		finished.current = { refused: refused && shown.current };
		scheduleLayout((revision) => revision + 1);
	}, [scheduleLayout]);
	const current = useCallback(() => barrier.current?.promise ?? null, []);
	useLayoutEffect(() => {
		shown.current = surface;
		if (finished.current == null || barrier.current == null) return;
		const settled = barrier.current;
		const { refused } = finished.current;
		barrier.current = null;
		finished.current = null;
		settled.resolve(refused);
	});
	useEffect(() => () => {
		barrier.current?.resolve(false);
		barrier.current = null;
		finished.current = null;
	}, []);
	return useMemo(() => ({ begin, finish, current }), [begin, finish, current]);
}

/** Say whether a form holds typed text nobody has saved, so a reload the page
 * starts by itself waits for it, and an act on the page that reloads it asks
 * first. `name`
 * lets a reload that brings the form back leave it out. For a form a person may
 * leave without being asked. One that asks before it is left registers with `useChangeGroup`,
 * which says this too. A form drawn outside a session, such as the setup
 * screen's, has nobody to tell. */
export function useUnsavedForm(unsaved: boolean, name: string | null = null, onPage = false): void {
	const mark = useContext(CommitmentContext)?.mark;
	const [token] = useState(() => Symbol("form"));
	useLayoutEffect(() => {
		if (!unsaved || mark == null) return;
		mark(token, true, name, onPage);
		return () => mark(token, false);
	}, [mark, token, unsaved, name, onPage]);
}

/** Register one form-owned draft. The getter stays current without replacing
 * the provider registry or coupling sibling forms to one combined state. The
 * setup screen draws some of these forms with no provider and nothing to ask.
 * With no `key` the form stands on no card that asks as it closes. It still
 * holds a reload, and a move of the page it goes with. */
export function useChangeGroup(key: string | null, group: ChangeGroupInput): void {
	// The two verbs, not the registry they came from. These effects depend on
	// being able to call them and on nothing else about the boundary, and taking
	// them out here says so in the dependency lists below instead of leaving
	// `boundary.register` there as a path a reader has to trust is stable.
	const boundary = useContext(CommitmentContext);
	const register = boundary?.register;
	const unregister = boundary?.unregister;
	const onPage = useContext(GoesWithPage);
	const hiddenTab = useContext(HiddenTab);
	useUnsavedForm(group.dirty, key, onPage);
	const [token] = useState(() => Symbol("form"));
	// Publish the callbacks and dirty flag together after React commits.
	// A pending render cannot change what a close request will discard.
	const latest = useRef({ group, hiddenTab });
	useLayoutEffect(() => {
		latest.current = { group, hiddenTab };
	}, [group, hiddenTab]);
	useLayoutEffect(() => () => unregister?.(token), [unregister, token]);
	useLayoutEffect(() => {
		register?.(token, {
			name: key,
			onPage,
			dirty: () => latest.current.group.dirty,
			lead: group.lead,
			discard: () => latest.current.group.discard(),
			settling: () => latest.current.group.settling?.() ?? null,
			reveal: () => latest.current.group.reveal?.(),
			show: () => latest.current.group.onShow ?? latest.current.hiddenTab,
		});
	}, [register, token, key, onPage, group.lead]);
}

/** Close the card one form is drawn on, asking first about what it holds. With
 * no provider there is nobody to ask, and the card just closes. */
export function useCloseForm(key: string, close: () => void): () => void {
	const boundary = useContext(CommitmentContext);
	return () => boundary == null ? close() : boundary.request(close, { only: [key] });
}

/** The answer to the browser asking whether the page may unload. */
export function askBeforeLeaving(
	{ unsaved, unloading }: Pick<CommitmentBoundary, "unsaved" | "unloading">,
	loses: () => boolean,
): (event: BeforeUnloadEvent) => void {
	return (event) => {
		if (unloading() || (!unsaved() && !loses())) return;
		event.preventDefault();
		event.returnValue = "";
	};
}

/** Asks before the reader closes or reloads the page over work it alone holds:
 * an unsaved form, or what a reload it started itself would wait for. */
export function LeavePrompt() {
	const commitments = useCommitments();
	const store = useRoomsStore();
	const session = useSession();
	useEffect(() => {
		const beforeUnload = askBeforeLeaving(commitments, () => reloadLosesWork({ store, session }));
		addEventListener("beforeunload", beforeUnload);
		return () => removeEventListener("beforeunload", beforeUnload);
	}, [commitments, store, session]);
	return null;
}

/** Rooms' conventional rendering of the headless commitment question. It is
 * mounted beside the application rather than inside the surface it guards, so
 * it stacks over either a page or any depth of modal form. */
export function CommitmentPrompt() {
	const commitments = useCommitments();
	const dialog = useRef<HTMLDialogElement>(null);
	const close = useRef<HTMLButtonElement>(null);
	const { held, onExited } = useHeldModal(commitments.pending);
	useModalDialog(dialog, commitments.keep, close, commitments.pending, onExited);
	if (!held) return null;
	return (
		<dialog ref={dialog} className="modal" aria-labelledby="settingsUnsavedTitle">
			<ModalCard>
				<div className="modal-body">
					<ModalHead
						title={discardChangesTitle}
						titleId="settingsUnsavedTitle"
						closeRef={close}
						onClose={commitments.keep}
					/>
					<p className="lead" id="settingsUnsavedMessage">{commitments.lead}</p>
					{commitments.error !== "" && <Said kind="failure">{commitments.error}</Said>}
					<div className="actions">
						<Button
							id="settingsUnsavedKeep"
							type="button"
							variant="quiet"
							disabled={commitments.busy}
							onClick={commitments.keep}
						>
							{unsavedKeep}
						</Button>
						<Button
							id="settingsUnsavedDiscard"
							type="button"
							variant="danger"
							busy={commitments.busy}
							onClick={() => void commitments.discard()}
						>
							{unsavedDiscard}
						</Button>
					</div>
				</div>
			</ModalCard>
		</dialog>
	);
}
