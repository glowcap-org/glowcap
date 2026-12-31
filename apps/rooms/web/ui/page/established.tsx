// The session UI: router, shell, overlays. The boot graph does not import
// this module, so the opening screen and a first-time session choice do not
// download the conversation. `main.tsx` starts this import as soon as it
// knows a session exists, beside the connect, so the splash covers both.

import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { CapabilitySetProvider } from "../settings/CapabilitySetModel.tsx";
import { CommitmentPrompt, CommitmentProvider, LeavePrompt } from "../behavior/commitment.tsx";
import { RoomsSessionProvider } from "../controller/session.ts";
import { bindRoomsRouting, RoomsRouter } from "./router.tsx";
import type { RoomsSessionController } from "../controller/session.ts";
import type { UnsavedForms } from "../behavior/unsaved_forms.ts";

export { bindRoomsRouting };

export function EstablishedSession(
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
