// Opens this tab's one session: the one it chose, or the one setup asks for.
import { roomsErrorIn } from "../../../../lib/error_codes.ts";
import { refusalText } from "../../../../lib/text/failure.ts";
import { managedSessionText as managedText } from "../../../../lib/text/managed_session.ts";
import { savedWorkspaceTitle } from "../../../../lib/text/session.ts";
import type { RoomsPageContext } from "../../page.ts";
import {
	coldWorkspace,
	forgetWorkspaceResume,
	pinnedWorkspace,
	pinWorkspace,
	recordWorkspaceChoice,
	rememberOpenWorkspace,
	resumeWorkspaceIntent,
	workspaceChosen,
} from "../../rooms/workspace_choice.ts";
import { serverInUse } from "../../server/server_choice.ts";
import { ManagedSessionStartupFailure, openManagedSession } from "../../session/managed/open.ts";
import * as store from "../../store.ts";
import { setupRefusal } from "../browser_actions.ts";
import { standOnActive } from "../navigate.ts";
import { keepsTyped } from "../places.ts";
import type { SetupReason } from "./setup.tsx";
import type { Report } from "./trouble.ts";

type Opened = Awaited<ReturnType<typeof openManagedSession>>;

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

export function createSessionStart(page: RoomsPageContext, report: Report): SessionStart {
	const { projection } = page;
	let opening: Promise<Opened> | null = null;
	let recovering: string | null = null;
	let openedId: string | null = null;

	const openFresh = async (selection: "saved" | "local"): Promise<Opened> => {
		// The session dials through this server for as long as the page lives, so
		// what the page says of its server is this one read.
		const server = serverInUse();
		projection.set({ server: server == null ? null : { ...server, directory: null } });
		const opened = await openManagedSession(
			report,
			selection,
			(error, origin) => store.noteSessionOpenFailure(projection, error, origin),
			recovering,
			server?.base,
		);
		page.managedSession = opened.session;
		opened.session.openings.keepsPage = () => keepsTyped(page, standOnActive);
		openedId = opened.id;
		addEventListener("pagehide", () => {
			void opened.session.close().catch((error) =>
				store.noteTrouble(projection, managedText.workspaceShutdown, refusalText(error))
			);
		}, { once: true });
		return opened;
	};
	const open = (selection: "saved" | "local"): Promise<Opened> =>
		opening ??= openFresh(selection).catch((error) => {
			// A failed opening can be retried after its owner has retired. Failed
			// cleanup keeps the rejection so another Store cannot take its lock.
			if (!(error instanceof ManagedSessionStartupFailure)) opening = null;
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
					recoveryError: setupRefusal(projection, error),
					contended: roomsErrorIn(error)?.code === "workspace-already-open",
					pin: requested ?? pinnedWorkspace(),
				},
			};
		}
		const unkept = (requested == null ? null : recordWorkspaceChoice(true) ?? forgetWorkspaceResume()) ??
			rememberOpenWorkspace();
		if (unkept) store.toast(projection, "failure", refusalText(unkept));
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
