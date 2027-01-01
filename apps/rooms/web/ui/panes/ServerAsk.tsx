// The server dialog an act opens in the workspace when it needs a Rooms
// server and the page has none: the question session choice asks before
// Attach, asked where the act was, leading with what the act needs a server
// for. A session that has opened keeps its server, so saving reloads the page,
// standing at the act's own address so it picks up there.

import { saveAndReload } from "../../../lib/text/controls.ts";
import { sessionServerTitle } from "../../../lib/text/session.ts";
import { reloadNow } from "../browser/opening_screen.ts";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { pageBase } from "../browser/base_path.ts";
import { joinAddressHolds } from "../rooms/route_address.ts";
import { ServerDialog } from "../settings/ServerDialog.tsx";
import { JOIN_FORM, SERVER_ASK_GROUP, SESSION_ATTACH_GROUP } from "../settings/change_groups.ts";
import { useRequestReload } from "../settings/request_reload.ts";
import { sessionOffer } from "../rooms/session_offer.ts";
import * as store from "../store.ts";

export function ServerAsk() {
	const projection = useRoomsProjection();
	const ask = useRoomsState((state) => state.serverAsk);
	const requestReload = useRequestReload();
	const resume = ask?.resume == null ? null : new URL(ask.resume.replace(/^\//, ""), pageBase());
	const carriesJoin = resume != null && joinAddressHolds(resume, store.answers(projection));
	const carriesAttach = resume != null && sessionOffer(resume) != null;
	const saved = () => {
		// The act's address is a route under the page base, so the reload lands
		// on it under whatever base this build has.
		if (resume != null) {
			globalThis.history.replaceState(globalThis.history.state, "", resume);
		}
		reloadNow();
	};
	return (
		<ServerDialog
			title={sessionServerTitle}
			titleId="serverAskTitle"
			lead={ask?.lead ?? ""}
			saveLabel={saveAndReload}
			open={ask != null}
			group={SERVER_ASK_GROUP}
			onClose={() => store.dismissServerAsk(projection)}
			onSaved={saved}
			requestSave={(save) =>
				requestReload(save, {
					except: [
						SERVER_ASK_GROUP,
						...(carriesAttach ? [SESSION_ATTACH_GROUP] : []),
						...(carriesJoin ? [JOIN_FORM] : []),
					],
				})}
		/>
	);
}
