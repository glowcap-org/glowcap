// The dialog that chooses a Rooms server, wherever it opens: over session
// setup, from the server card in Settings, and in the workspace when an act
// reaches through a server the page has none of. The lead says why it is open
// and what saving leads to, and the form is the one the card holds in place.

import { type ReactNode, Suspense } from "react";
import { arriving } from "../behavior/lazy.ts";
import { loadServerChoice } from "./loads.ts";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { LoadingSurface } from "../controls/Loading.tsx";
import { Submodal } from "../controls/Submodal.tsx";
import { useCloseForm } from "../behavior/commitment.tsx";
import { SERVER_ADDRESS_GROUP } from "../behavior/change_groups.ts";
import type { RequestServerSave } from "./ServerChoice.tsx";

const ServerChoice = arriving(loadServerChoice, (module) => module.ServerChoice);

export function ServerDialog(
	{ title, titleId, lead, saveLabel, open, group = SERVER_ADDRESS_GROUP, onClose, onSaved, requestSave, children }: {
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
		/** What else the dialog offers, under the form. */
		children?: ReactNode;
	},
) {
	const close = useCloseForm(group, onClose);
	return (
		<Submodal title={title} titleId={titleId} open={open} onClose={close}>
			<p className="lead guidance">{lead}</p>
			<ErrorBoundary part={title}>
				<Suspense fallback={<LoadingSurface what={title} layout="pane" />}>
					<ServerChoice
						framed
						group={group}
						saveLabel={saveLabel}
						onSaved={onSaved}
						requestSave={requestSave}
					/>
					{children}
				</Suspense>
			</ErrorBoundary>
		</Submodal>
	);
}
