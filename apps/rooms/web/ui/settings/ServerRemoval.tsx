// The last row of the server dialog: forgetting the address this browser saved.
// The question replaces the row, and going ahead reloads the page.

import { useState } from "react";
import { refusalText } from "../../../lib/text/failure.ts";
import {
	serverRemoveAct,
	serverRemoveCommit,
	serverRemoveConfirm,
	serverRemoveKeep,
	serverRemoveSaid,
	serverSavedName,
} from "../../../lib/text/settings_panels.ts";
import { reloadNow } from "../boot.ts";
import { Confirm } from "../Confirm.tsx";
import { EntryAct, EntryActs } from "../EntryAct.tsx";
import { servedByRooms } from "../page_base.ts";
import { Said } from "../Said.tsx";
import { chooseServer } from "../server_choice.ts";
import { useRequestReload } from "./request_reload.ts";

export function ServerRemoval() {
	const requestReload = useRequestReload();
	const [asking, setAsking] = useState(false);
	const [why, setWhy] = useState("");
	return (
		<div className="group well">
			<EntryActs>
				{asking
					? (
						<li className="entry">
							<Confirm
								label={serverRemoveConfirm}
								say={serverRemoveSaid(servedByRooms())}
								keep={serverRemoveKeep}
								commit={serverRemoveCommit}
								keepId="serverRemoveKeep"
								commitId="serverRemoveCommit"
								onKeep={() => {
									setAsking(false);
									setWhy("");
								}}
								onCommit={() =>
									requestReload(() => {
										const refused = chooseServer(null);
										if (refused == null) reloadNow();
										else setWhy(refusalText(refused));
									})}
							/>
							{why !== "" && <Said id="serverRemoveRefused" kind="failure">{why}</Said>}
						</li>
					)
					: (
						<EntryAct
							name={serverSavedName}
							id="serverRemove"
							act={serverRemoveAct}
							onClick={() => setAsking(true)}
						/>
					)}
			</EntryActs>
		</div>
	);
}
