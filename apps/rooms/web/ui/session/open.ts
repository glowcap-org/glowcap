// The startup anchor and saved strong fields choose actual authority. A local
// storage document or an inventory row cannot reconstruct an attached view.
import type { Report } from "../state/view/trouble.ts";
import { failureView, LocalRefusal } from "../../../lib/text/failure.ts";
import { sessionNotices } from "../../../lib/text/session_notices.ts";
import { applicationModule } from "../rust/application.ts";
import type { OpenOrigin, OpenSession } from "../state/open_session.ts";
import type { RoomsStore } from "../state/store.ts";
import { bindLinkToPage } from "./link/link_binding.ts";
import { RoomsSession } from "./session.ts";
import { openingWorkspace, requireWorkspaceOpen } from "./workspace/workspace_choice.ts";
import { ACTIVE_VIEW, type WorkspaceSnapshot } from "./model.ts";
import type {
	RoomsManagedApplication,
	RoomsManagedWorkspace,
} from "../../../../../zig-out/wasm/rooms/rooms_browser.js";

function sharedSessionFull(error: unknown, origin: OpenOrigin): boolean {
	return origin === "attached" && failureView(error).code === "storage-capacity";
}

function openingError(error: unknown, origin: OpenOrigin): unknown {
	return sharedSessionFull(error, origin) ? new LocalRefusal("shared-session-full", { cause: error }) : error;
}

export class SessionStartupFailure extends LocalRefusal {
	constructor(cause: unknown, readonly cleanup: unknown, origin: OpenOrigin) {
		const full = sharedSessionFull(cause, origin);
		super(full ? "shared-session-full" : "session-startup-failed", { cause: [cause, cleanup] });
	}
}

/** Open this tab's session, as `selection` says, dialing through `server` when
 * there is one. A failure is rejected as it
 * is, once its opening is let go of, and `failed` hears it first with where
 * it arose. */
export function openSession(
	report: Report,
	selection: "saved" | "local",
	failed: (error: unknown, origin: OpenOrigin) => void,
	recovery: string | null,
	server: string | undefined,
): Promise<{
	session: RoomsSession;
	local: boolean;
	id: string;
}> {
	const admission = document.documentElement.dataset.roomsSessionAdmission;
	const opening = openingWorkspace(selection, recovery);
	let refusedByPage: LocalRefusal | null = null;
	const application = new (applicationModule().RoomsManagedApplication)(
		opening.id,
		opening.mode === "existing",
		report,
		admission,
		server,
		() => {
			try {
				requireWorkspaceOpen(opening);
			} catch (error) {
				// The application can relay this exception as a platform error.
				// The page still owns the exact reason it refused admission.
				if (error instanceof LocalRefusal) refusedByPage = error;
				throw error;
			}
		},
	);
	return openOn(application, report, selection, (error, origin) => failed(refusedByPage ?? error, origin)).then(
		(opened) => ({ ...opened, id: opening.id }),
		(error: unknown) => {
			throw error instanceof SessionStartupFailure ? error : refusedByPage ?? error;
		},
	);
}

/** Open the session `openSession` opens, through `application`. */
export async function openOn(
	application: RoomsManagedApplication,
	report: Report,
	selection: "saved" | "local",
	failed: (error: unknown, origin: OpenOrigin) => void,
): Promise<{
	session: RoomsSession;
	local: boolean;
}> {
	let origin: OpenOrigin = "this-browser";
	let custody: RoomsManagedWorkspace | null = null;
	let workspace: RoomsManagedWorkspace | null = null;
	let session: RoomsSession | null = null;
	let freed = false;
	const closeOpening = async () => {
		if (freed) return;
		if (session != null) await session.close();
		else {
			await application.close();
			workspace?.free();
			custody?.free();
			application.free();
		}
		freed = true;
	};
	try {
		const heldCustody: RoomsManagedWorkspace = await application.workspace();
		custody = heldCustody;
		const home: WorkspaceSnapshot = await heldCustody.snapshot();
		// Choosing a replacement must not depend on restoring the old peer.
		// Local custody keeps the saved selection until the new choice commits.
		const local = selection === "local" ||
			!home.intent.accesses?.some((row) => row.id === ACTIVE_VIEW && row.access != null);
		if (!local) origin = "attached";
		const heldWorkspace: RoomsManagedWorkspace = local
			? await application.workspace()
			: await application.savedWorkspace(ACTIVE_VIEW);
		workspace = heldWorkspace;
		session = new RoomsSession(application, heldWorkspace, heldCustody, report, local);
		await session.start();
		// Restore management by the separately saved strong fields. The active
		// view's inventory supplies no new control and cannot widen this set.
		if (selection === "saved") {
			session.initializeManagement(
				local,
				(home.intent.accesses ?? [])
					.filter((row) => row.control != null)
					.map((row) => row.id),
			);
		}
		return { session, local };
	} catch (error) {
		// Failed cleanup leaves the original owner available to the error's
		// recovery action; never open another Store while it still holds a lock.
		try {
			await closeOpening();
		} catch (cleanup) {
			throw new SessionStartupFailure(error, cleanup, origin);
		}
		failed(error, origin);
		throw openingError(error, origin);
	}
}

/** What a page shows of the session it opened. */
interface OpeningPage {
	readonly store: RoomsStore;
	readonly openSession: OpenSession;
}

/** Show `session` as `page`'s: which kind it is, and for one attached
 * elsewhere, its link bound to the page and the link to the session, read once
 * its link answers, on this link or a later one. A read that fails for another
 * reason stays on the page with its failure and the way to read it again.
 * Nothing here waits on the link, so a page whose link is lost while it opens
 * still opens, and the link's notice says why it waits. The link is bound only
 * now, because a bound link probes the observation that `start` registers.
 * Returns the stop. */
export function presentSession(
	page: OpeningPage,
	session: RoomsSession,
	report: Report,
): () => void {
	const link = session.link;
	if (link == null) {
		page.openSession.set({ kind: "local" });
		return () => {};
	}
	page.openSession.set({ kind: "attached", sturdyref: null });
	const stopLink = bindLinkToPage(page.store, link);
	let reading: Promise<void> | null = null;
	// A link replaced a read under way, which the loss may have ended
	// unanswered, so one more read follows it.
	let again = false;
	/** Read the session's link, unless the page shows it. A read under way is
	 * joined. It settles once the page shows what the read found. */
	const read = (): Promise<void> => {
		const shown = page.openSession.getSnapshot();
		if (shown.kind !== "attached" || shown.sturdyref != null) return Promise.resolve();
		reading ??= session.request((workspace) => workspace.publish()).then((sturdyref: string) => {
			const now = page.openSession.getSnapshot();
			if (now.kind === "attached" && now.sturdyref == null) {
				page.openSession.set({ kind: "attached", sturdyref });
			}
		}, (error: unknown) => {
			// A read the link ended is read again over the next link.
			if (session.linkEnded(error)) return;
			report(sessionNotices.capabilityExport, error);
			const now = page.openSession.getSnapshot();
			if (now.kind === "attached" && now.sturdyref == null) {
				page.openSession.set({
					kind: "attached",
					sturdyref: null,
					unread: { failure: error, readAgain: read },
				});
			}
		}).finally(() => {
			reading = null;
			if (again) {
				again = false;
				void read();
			}
		});
		return reading;
	};
	const stopReading = session.onRelink(() => {
		if (reading == null) void read();
		else again = true;
	});
	void read();
	return () => {
		stopReading();
		stopLink();
	};
}

/** Run `open`, which opens the page over `session`. A page that does not open stops
 * what `stop` names and closes its session, so nothing dials behind the page
 * that says it did not open. */
export async function closingOnFailure(
	session: RoomsSession,
	stop: () => void,
	open: () => Promise<void>,
): Promise<void> {
	try {
		await open();
	} catch (error) {
		stop();
		try {
			await session.close();
		} catch (cleanup) {
			throw new SessionStartupFailure(error, cleanup, session.local ? "this-browser" : "attached");
		}
		throw openingError(error, session.local ? "this-browser" : "attached");
	}
}
