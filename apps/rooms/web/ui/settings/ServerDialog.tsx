// The dialog that chooses a Rooms server, wherever it opens: over session
// setup, from the server card in Settings, and in the workspace when an act
// reaches through a server the page has none of. The lead says why it is open
// and what saving leads to, and the form is the one the card holds in place.

import { Submodal } from "../Submodal.tsx";
import { useCloseForm } from "../commitment.tsx";
import { SERVER_ADDRESS_GROUP } from "./change_groups.ts";
import { type RequestServerSave, ServerChoice } from "./ServerChoice.tsx";

export function ServerDialog(
	{ title, titleId, lead, saveLabel, open, group = SERVER_ADDRESS_GROUP, onClose, onSaved, requestSave }: {
		title: string;
		titleId: string;
		lead: string;
		saveLabel: string;
		open: boolean;
		group?: string;
		onClose: () => void;
		/** Runs once the choice is kept. By default the page reloads under it. */
		onSaved?: () => void;
		requestSave?: RequestServerSave;
	},
) {
	const close = useCloseForm(group, onClose);
	return (
		<Submodal title={title} titleId={titleId} open={open} onClose={close}>
			<p className="lead guidance">{lead}</p>
			<ServerChoice framed group={group} saveLabel={saveLabel} onSaved={onSaved} requestSave={requestSave} />
		</Submodal>
	);
}
