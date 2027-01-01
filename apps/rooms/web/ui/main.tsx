// Opens Rooms in this tab. Read `start` for the order things happen in. Each
// step is a file in `app/start/`.
//
// `page.html` has been showing its opening screen since the first parse. The
// first thing drawn here takes that screen down, and a step that fails before
// then says why on it.

import { addressOfActive, navigateTo } from "./app/navigate.ts";
import { createAppActs } from "./app/create_app_acts.ts";
import { finishBrowserDataDeletion, reloadWhenAnotherTabDeletes } from "./app/browser_data.ts";
import { loadRooms } from "./app/start/load_rooms.ts";
import { takeSessionOffer } from "./app/start/take_session_offer.ts";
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
import { RoomsTab } from "./session/tab.ts";
import { syncWorkspaceReset } from "./session/workspace/workspace_choice.ts";
import { bindViewPreferences } from "./state/view/view_preferences.ts";
import { refusalText } from "../../lib/text/failure.ts";

const tab = new RoomsTab();
const report = troubleReport(tab.store);
const build = servedPageBuild(document);
const buildReload = watchTab(tab, build);
const sessions = createSessionStart(tab, report);
const app = createAppActs(tab, navigateTo, addressOfActive, () => sessions.open("local"));
const screen = createScreen(tab.store, app);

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
	addEventListener("pagehide", bindViewPreferences(tab.store), { once: true });
	reloadWhenAnotherTabDeletes();

	// A session keeps the server it opens with, so a link that offers a server
	// is answered first.
	await answerServerOffer(tab.store, screen);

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
	await showApp({ tab, app, screen, report, buildReload, session, local });
}

void start().catch(sayDidNotOpen);
