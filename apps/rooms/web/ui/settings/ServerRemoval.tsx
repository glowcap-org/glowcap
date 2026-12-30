// The server dialog's last act: removing the address this browser saved. The
// question replaces the button, and going ahead reloads the page.

import { useState } from "react";
import { refusalText } from "../../../lib/text/failure.ts";
import {
	serverRemoveAct,
	serverRemoveCommit,
	serverRemoveConfirm,
	serverRemoveKeep,
	serverRemoveSaid,
} from "../../../lib/text/settings_panels.ts";
import { reloadNow } from "../boot.ts";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { servedByRooms } from "../page_base.ts";
import { Said } from "../Said.tsx";
import { chooseServer } from "../server_choice.ts";
import { useRequestReload } from "./request_reload.ts";

export function ServerRemoval() {
	const requestReload = useRequestReload();
	const [asking, setAsking] = useState(false);
	const [why, setWhy] = useState("");
	if (!asking) {
		return (
			<div className="actions">
				<Button id="serverRemove" variant="quiet" onClick={() => setAsking(true)}>{serverRemoveAct}</Button>
			</div>
		);
	}
	return (
		<>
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
		</>
	);
}
