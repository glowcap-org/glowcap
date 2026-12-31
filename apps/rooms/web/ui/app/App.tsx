// The app once a session is open: what every screen stands in, around the
// routes. `start/show_app.tsx` imports it late, so the opening screen and a
// first-time session choice do not download the conversation.

import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { CapabilitySetProvider } from "../settings/CapabilitySetModel.tsx";
import { CommitmentPrompt, CommitmentProvider, LeavePrompt } from "../behavior/commitment.tsx";
import { RoomsSessionProvider } from "../controller/session.ts";
import { bindRoomsRouting, RoomsRouter } from "./routes.tsx";
import type { RoomsSessionController } from "../controller/session.ts";
import type { UnsavedForms } from "../behavior/unsaved_forms.ts";

// Handed on from here so the routes download with the app.
export { bindRoomsRouting };

export function App(
	{ session, unsavedForms }: { session: RoomsSessionController; unsavedForms: UnsavedForms },
) {
	return (
		<RoomsSessionProvider value={session}>
			<CommitmentProvider unsavedForms={unsavedForms}>
				<CapabilitySetProvider>
					<ErrorBoundary part="page">
						<RoomsRouter />
					</ErrorBoundary>
				</CapabilitySetProvider>
				<CommitmentPrompt />
				<LeavePrompt />
			</CommitmentProvider>
		</RoomsSessionProvider>
	);
}
