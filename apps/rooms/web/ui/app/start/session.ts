// Opens this tab's one session: the one it chose, or the one setup asks for.
import { roomsErrorIn } from "../../../../lib/error_codes.ts";
import { refusalText } from "../../../../lib/text/failure.ts";
import { sessionNotices } from "../../../../lib/text/session_notices.ts";
import { savedWorkspaceTitle } from "../../../../lib/text/session.ts";
import type { RoomsTab } from "../../session/tab.ts";
import {
	coldWorkspace,
	forgetWorkspaceResume,
	pinnedWorkspace,
	pinWorkspace,
	recordWorkspaceChoice,
	rememberOpenWorkspace,
	resumeWorkspaceIntent,
	workspaceChosen,
} from "../../session/workspace/workspace_choice.ts";
import { reloadNow } from "../../browser/opening_screen.ts";
import { serverInUse } from "../../server/server_choice.ts";
import { openSession, SessionStartupFailure } from "../../session/open.ts";
import * as state from "../../state/all.ts";
import { setupRefusal } from "../../session/link/attached_failure.ts";
import { standOnActive } from "../navigate.ts";
import { keepsTyped } from "../places.ts";
import type { SetupReason } from "./setup.tsx";
import { endWithPage } from "./watch_tab.ts";
import type { Report } from "../../state/view/trouble.ts";

type Opened = Awaited<ReturnType<typeof openSession>>;

/** A session to show, or why setup has to ask for one. */
type Chosen = { opened: Opened; setup?: never } | { opened?: never; setup: SetupReason };

export interface SessionStart {
	/** Open the saved session, or this browser's own. Every call shares the one
	 * opening. */
	open(selection: "saved" | "local"): Promise<Opened>;
	/** Open the session this tab chose before, if it chose one. */
	openChosen(): Promise<Chosen>;
	/** Have the next opening recover the saved session `id`. */
	recover(id: string | null): void;
	/** Stop recovering the saved session `id`, because it was deleted. */
	forget(id: string): void;
	/** The saved session this page holds open. */
	openedId(): string | null;
}

export function createSessionStart(tab: RoomsTab, report: Report): SessionStart {
	const { store } = tab;
	let opening: Promise<Opened> | null = null;
	let recovering: string | null = null;
	let openedId: string | null = null;

	const openFresh = async (selection: "saved" | "local"): Promise<Opened> => {
		// The session dials through this server for as long as the page lives, so
		// what the page says of its server is this one read.
		const server = serverInUse();
		store.set({ server: server == null ? null : { ...server, directory: null } });
		const opened = await openSession(
			report,
			selection,
			(error, origin) => state.noteSessionOpenFailure(store, error, origin),
			recovering,
			server?.base,
		);
		tab.session = opened.session;
		opened.session.openings.keepsPage = () => keepsTyped(tab, standOnActive);
		openedId = opened.id;
		endWithPage(() => {
			void opened.session.close().catch((error) =>
				state.noteTrouble(store, sessionNotices.workspaceShutdown, refusalText(error))
			);
		}, reloadNow);
		return opened;
	};
	const open = (selection: "saved" | "local"): Promise<Opened> =>
		opening ??= openFresh(selection).catch((error) => {
			// A failed opening can be retried after its owner has retired. Failed
			// cleanup keeps the rejection so another Store cannot take its lock.
			if (!(error instanceof SessionStartupFailure)) opening = null;
			throw error;
		});

	const openChosen = async (): Promise<Chosen> => {
		const cold = coldWorkspace();
		if (cold !== null) {
			const refused = pinWorkspace(cold);
			if (refused) throw refused;
		}
		const requested = resumeWorkspaceIntent();
		if (requested == null && !workspaceChosen()) return { setup: {} };
		let opened: Opened;
		try {
			opened = await open("saved");
		} catch (error) {
			const refused = requested == null ? null : forgetWorkspaceResume();
			if (refused != null) report(savedWorkspaceTitle, refused);
			return {
				setup: {
					recoveryError: setupRefusal(store, error),
					contended: roomsErrorIn(error)?.code === "workspace-already-open",
					pin: requested ?? pinnedWorkspace(),
				},
			};
		}
		const unkept = (requested == null ? null : recordWorkspaceChoice(true) ?? forgetWorkspaceResume()) ??
			rememberOpenWorkspace();
		if (unkept) state.toast(store, "failure", refusalText(unkept));
		return { opened };
	};

	return {
		open,
		openChosen,
		recover: (id) => void (recovering = id),
		forget: (id) => {
			if (recovering === id) recovering = null;
		},
		openedId: () => openedId,
	};
}
