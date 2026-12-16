// A tab pins the workspace it has open. The choice on this browser survives
// the tab and selects the next cold launch. Neither record contains access.
// These are records only: `choose_workspace.ts` reloads the page onto a choice.
import { LocalRefusal } from "../../lib/text/failure.ts";
import { localArea, type PageStorage, sessionArea } from "./page_storage.ts";
import { restoredMarksOf } from "./session/managed/restore_marks.ts";

const TAB = "rooms.managed-tab";
const RESUME = "rooms.resume-workspace";
const LAST = "rooms.last-workspace";
const PREFIX = "rooms.workspace-choice.";
const DELETING = "rooms.workspace-deleting.";
const STARTING = "rooms.workspace-starting.";
export const PROFILE_RESET = "rooms.deleted";
const RESET_SEEN = "rooms.profile-reset-seen";
const validId = (id: string) => /^[a-zA-Z0-9-]{1,64}$/.test(id);

export function pinWorkspace(id: string): LocalRefusal | null {
	if (!validId(id)) return new LocalRefusal("tab-identity-invalid");
	return syncWorkspaceReset() ?? sessionArea.write(TAB, id);
}

/** A tab can miss the reset event while it is suspended. Remember the reset
 * it has seen and retire any pin from before that reset. */
export function syncWorkspaceReset(): LocalRefusal | null {
	const reset = localArea.read(PROFILE_RESET);
	if (reset == null || sessionArea.read(RESET_SEEN) === reset) return null;
	return retireTabWorkspace() ?? sessionArea.write(RESET_SEEN, reset);
}

export function retireTabWorkspace(): LocalRefusal | null {
	return sessionArea.remove(TAB) ?? sessionArea.remove(RESUME);
}

/** Pin workspace `id` to this tab for its next load, or a new tab identity,
 * which takes setup to the chooser, when `id` is null. A refusal leaves the
 * tab's earlier pin. */
export function pinChosenWorkspace(id: string | null): LocalRefusal | null {
	const prior = sessionArea.read(TAB);
	const refused = pinWorkspace(id ?? crypto.randomUUID());
	if (refused) return refused;
	const intended = id == null ? sessionArea.remove(RESUME) : sessionArea.write(RESUME, id);
	if (intended == null) return null;
	const rollback = prior == null ? sessionArea.remove(TAB) : pinWorkspace(prior);
	return rollback ?? intended;
}

export function resumeWorkspaceIntent(): string | null {
	const id = sessionArea.read(RESUME);
	return id != null && id === sessionArea.read(TAB) && validId(id) ? id : null;
}

export function forgetWorkspaceResume(): LocalRefusal | null {
	return sessionArea.remove(RESUME);
}

export function tabIdentity(storage: PageStorage = sessionArea): string {
	if (storage === sessionArea) {
		const refused = syncWorkspaceReset();
		if (refused != null) throw refused;
	}
	let id = storage.read(TAB);
	if (id === null) {
		id = crypto.randomUUID();
		const refused = storage.write(TAB, id);
		if (refused) throw refused;
	}
	if (!validId(id)) throw new LocalRefusal("tab-identity-invalid");
	return id;
}

export interface WorkspaceOpening {
	readonly id: string;
	readonly mode: "existing" | "new" | "retry";
	readonly profile: string | null;
}
let setupAttempt: WorkspaceOpening | null = null;

/** Resume and recovery use exact saved storage. Setup can retry its own
 * unfinished creation while its under-lock startup mark still stands. */
export function openingWorkspace(selection: "saved" | "local", recovery: string | null = null): WorkspaceOpening {
	const profile = localArea.readOrRefuse(PROFILE_RESET);
	const id = sessionArea.readOrRefuse(TAB);
	if (id != null && !validId(id)) throw new LocalRefusal("tab-identity-invalid");
	if (selection === "saved" || recovery != null || pinnedWorkspace() != null) {
		if (id == null || (recovery != null && id !== recovery)) throw new LocalRefusal("workspace-opening-changed");
		if (workspaceDeletionPending(id)) throw new LocalRefusal("workspace-deleting");
		return { id, mode: "existing", profile };
	}
	if (
		setupAttempt != null && setupAttempt.id === id && setupAttempt.profile === profile &&
		localArea.readOrRefuse(STARTING + setupAttempt.id) === "yes"
	) {
		if (workspaceDeletionPending(setupAttempt.id)) throw new LocalRefusal("workspace-deleting");
		return { ...setupAttempt, mode: "retry" };
	}
	const fresh = crypto.randomUUID();
	const refused = pinWorkspace(fresh);
	if (refused != null) throw refused;
	setupAttempt = { id: fresh, mode: "new", profile };
	return setupAttempt;
}

// A marked tab pin selects the saved identity and access held in IndexedDB.
export function pinnedWorkspace(): string | null {
	const id = sessionArea.read(TAB);
	return id !== null && validId(id) && localArea.read(PREFIX + id) === "yes" ? id : null;
}

export function workspaceChosen(): boolean {
	const id = pinnedWorkspace();
	return id != null && !workspaceDeletionPending(id);
}

export function recordWorkspaceChoice(chosen: boolean): LocalRefusal | null {
	if (chosen) return localArea.write(PREFIX + tabIdentity(), "yes");
	const id = sessionArea.read(TAB);
	return id === null ? null : localArea.remove(PREFIX + id);
}

/** Startup and deletion marks keep private storage reachable even if the
 * corresponding Store was never created or was already erased. */
export function workspaceMarks() {
	const saved = new Set<string>();
	const starting = new Set<string>();
	const deleting = new Set<string>();
	for (const key of localArea.keys()) {
		const prefix = key.startsWith(PREFIX)
			? PREFIX
			: key.startsWith(STARTING)
			? STARTING
			: key.startsWith(DELETING)
			? DELETING
			: null;
		if (prefix == null) continue;
		const id = key.slice(prefix.length);
		if (!validId(id) || localArea.read(key) !== "yes") continue;
		(prefix === PREFIX ? saved : prefix === STARTING ? starting : deleting).add(id);
	}
	return { saved, starting, deleting };
}

/** Keep a discoverable row through interrupted storage cleanup, including
 * workspaces that did not have a saved choice mark before deletion. */
export function markWorkspaceDeletion(id: string): LocalRefusal | null {
	return localArea.write(DELETING + id, "yes");
}

export function workspaceDeletionPending(id: string): boolean {
	return localArea.read(DELETING + id) === "yes";
}

/** Startup checks the marker again while it holds the workspace's lock. */
export function requireWorkspaceOpen(opening: WorkspaceOpening): void {
	if (localArea.readOrRefuse(PROFILE_RESET) !== opening.profile || sessionArea.readOrRefuse(TAB) !== opening.id) {
		throw new LocalRefusal("workspace-opening-changed");
	}
	if (localArea.readOrRefuse(DELETING + opening.id) === "yes") throw new LocalRefusal("workspace-deleting");
	const key = STARTING + opening.id;
	if (opening.mode === "retry" && localArea.readOrRefuse(key) !== "yes") {
		throw new LocalRefusal("workspace-opening-changed");
	}
	if (opening.mode === "new") {
		const refused = localArea.write(key, "yes");
		if (refused != null) throw refused;
	}
}

export function lastWorkspace(): string | null {
	const last = localArea.read(LAST);
	return last !== null && validId(last) && localArea.read(PREFIX + last) === "yes" && !workspaceDeletionPending(last)
		? last
		: null;
}

export function coldWorkspace(): string | null {
	if (sessionArea.read(TAB) !== null) return null;
	return lastWorkspace();
}

/** Forget what this browser marked about workspace `id` once its data is
 * gone. The last-opened hint is validated against the remaining choice
 * mark, because another workspace can write the shared hint at any time. */
export function forgetWorkspaceMarks(id: string): LocalRefusal | null {
	const restored = restoredMarksOf(id);
	for (const key of localArea.keys()) {
		const refused = key.startsWith(restored) ? localArea.remove(key) : null;
		if (refused != null) return refused;
	}
	return sessionArea.removeIf(TAB, id) ??
		sessionArea.removeIf(RESUME, id) ??
		localArea.remove(PREFIX + id) ??
		localArea.remove(STARTING + id) ??
		localArea.remove(DELETING + id);
}

/** Remember only a workspace that actually opened, including its saved access. */
export function rememberOpenWorkspace(): LocalRefusal | null {
	const id = tabIdentity();
	return localArea.removeIf(STARTING + id, "yes") ?? (localArea.read(LAST) === id ? null : localArea.write(LAST, id));
}
