// Opens Rooms in this tab. Read `start` for the order things happen in: load
// the Rust application, find out which session to open, open it, show the app.
// Each step is a file in `app/start/`.
//
// `page.html` has been showing its opening screen since the first parse. The
// first thing drawn here takes that screen down, and a step that fails before
// then says why on it.

import { addressOfActive, navigateTo } from "./app/navigate.ts";
import { createRoomsBrowserController } from "./app/browser_actions.ts";
import { finishBrowserDataDeletion, reloadWhenAnotherTabDeletes } from "./app/browser_data.ts";
import { loadRooms } from "./app/start/load_rooms.ts";
import { takeSessionOffer } from "./app/start/session_offer.ts";
import { answerServerOffer } from "./app/start/server_offer.tsx";
import { createSessionStart } from "./app/start/session.ts";
import { showSetup } from "./app/start/setup.tsx";
import { createScreen } from "./app/start/screen.tsx";
import { showApp } from "./app/start/show_app.tsx";
import { sayDidNotOpen, troubleReport } from "./app/start/trouble.ts";
import { watchTab } from "./app/start/watch_tab.ts";
import { noteBootPhase } from "./browser/opening_note.ts";
import { startOpeningMark } from "./browser/opening_screen.ts";
import { servedPageBuild } from "./browser/served_build.ts";
import { RoomsPage } from "./page.ts";
import { syncWorkspaceReset } from "./rooms/workspace_choice.ts";
import { bindViewPreferences } from "./store/view_preferences.ts";
import { refusalText } from "../../lib/text/failure.ts";

const page = new RoomsPage();
const report = troubleReport(page.projection);
const build = servedPageBuild(document);
const buildReload = watchTab(page, build);
const sessions = createSessionStart(page, report);
const browser = createRoomsBrowserController(page, navigateTo, addressOfActive, () => sessions.open("local"));
const screen = createScreen(page.projection, browser);

async function start(): Promise<void> {
	const offer = takeSessionOffer();
	startOpeningMark();
	noteBootPhase("peer");
	await loadRooms(build, offer.reload);

	// A deletion asked for before the last reload happens before anything opens
	// storage. Preferences are read after it, so a deleting tab reads the empty
	// storage and writes back nothing it held in memory.
	const deleted = await finishBrowserDataDeletion();
	const resetProblem = syncWorkspaceReset();
	addEventListener("pagehide", bindViewPreferences(page.projection), { once: true });
	reloadWhenAnotherTabDeletes();

	// A session keeps the server it opens with, so a link that offers a server
	// is answered first.
	await answerServerOffer(page.projection, screen);

	// Setup stays reachable before storage opens, including when what is saved
	// there cannot be read.
	if (offer.session != null || deleted != null || resetProblem != null) {
		await showSetup(screen, sessions, {
			capability: offer.session ?? "",
			error: resetProblem == null ? deleted ?? "" : refusalText(resetProblem),
		});
		return;
	}
	const chosen = await sessions.openChosen();
	if (chosen.setup != null) {
		await showSetup(screen, sessions, chosen.setup);
		return;
	}
	const { session, local } = chosen.opened;
	await showApp({ page, browser, screen, report, buildReload, session, local });
}

void start().catch(sayDidNotOpen);
