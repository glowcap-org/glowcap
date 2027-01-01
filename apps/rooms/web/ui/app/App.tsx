// The app once a session is open: what every screen stands in, around the
// routes. `start/show_app.tsx` imports it late, so the opening screen and a
// first-time session choice do not download the conversation.

import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { CapabilitySetProvider } from "../settings/CapabilitySetModel.tsx";
import { CommitmentPrompt, CommitmentProvider, LeavePrompt } from "../behavior/commitment.tsx";
import { SessionActsProvider } from "../session/acts.ts";
import { bindRoomsRouting, RoomsRouter } from "./routes.tsx";
import type { SessionActs } from "../session/acts.ts";
import type { UnsavedForms } from "../state/view/unsaved_forms.ts";

// Handed on from here so the routes download with the app.
export { bindRoomsRouting };

export function App(
	{ acts, unsavedForms }: { acts: SessionActs; unsavedForms: UnsavedForms },
) {
	return (
		<SessionActsProvider value={acts}>
			<CommitmentProvider unsavedForms={unsavedForms}>
				<CapabilitySetProvider>
					<ErrorBoundary part="page">
						<RoomsRouter />
					</ErrorBoundary>
				</CapabilitySetProvider>
				<CommitmentPrompt />
				<LeavePrompt />
			</CommitmentProvider>
		</SessionActsProvider>
	);
}
