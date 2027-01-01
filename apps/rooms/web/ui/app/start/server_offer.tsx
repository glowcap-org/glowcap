// Asks about a Rooms server this page's link offers.
import { settingsServerOffer, settingsServerRefused } from "../../../../lib/text/settings.ts";
import { markAssembled } from "../../browser/opening_screen.ts";
import { reachesLocalNetwork } from "../../server/local_network.ts";
import { chooseServer, serverOffer } from "../../server/server_choice.ts";
import { serverName } from "../../server/server_name.ts";
import type { PageProjection } from "../../store/projection.ts";
import * as store from "../../store.ts";
import type { Screen } from "./screen.tsx";

/** Take the offer out of the address whatever the answer. A link never changes
 * the server by itself. */
export async function answerServerOffer(projection: PageProjection, screen: Screen): Promise<void> {
	const offer = serverOffer(new URL(location.href));
	if (offer == null) return;
	globalThis.history.replaceState(globalThis.history.state, "", offer.rest);
	// An offer that is no server address is the link's defect, kept where
	// whoever is debugging the link looks, and the page opens as it would.
	if (offer.unreadable != null) {
		store.noteTrouble(projection, settingsServerOffer, `${settingsServerRefused} (${offer.unreadable})`);
	}
	const base = offer.base;
	if (base == null) return;
	const [{ ServerOffer }] = await Promise.all([import("../../panes/ServerOffer.tsx"), markAssembled()]);
	const use = await new Promise<boolean>((answer) =>
		screen.ask(
			<ServerOffer host={serverName(base)} local={reachesLocalNetwork(new URL(base))} onAnswer={answer} />,
		)
	);
	// A choice this browser cannot keep would leave the page on another server.
	const refused = use ? chooseServer(base) : null;
	if (refused != null) throw refused;
}
