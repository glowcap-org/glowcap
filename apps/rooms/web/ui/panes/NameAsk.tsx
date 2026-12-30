// The question an act raises when the directory it is for has no name for its
// reader. It opens over the page they are on, so they keep their place, and
// the act goes on once the name is taken. The form loads as it opens.

import { Suspense } from "react";
import { nameAskTitle } from "../../../lib/text/join.ts";
import { arriving, loadNameForm } from "../chunks.ts";
import { useCloseForm } from "../commitment.tsx";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { useRoomsState } from "../hooks.ts";
import { LoadingSurface } from "../Loading.tsx";
import { useLast } from "../modal.ts";
import { NAME_ASK_GROUP } from "../settings/change_groups.ts";
import { Submodal } from "../Submodal.tsx";

const NameForm = arriving(loadNameForm, (module) => module.NameForm);

export function NameAsk() {
	const ask = useRoomsState((state) => state.nameAsk);
	const shown = useLast(ask);
	const close = useCloseForm(NAME_ASK_GROUP, () => ask?.dismissed());
	return (
		<Submodal title={nameAskTitle} titleId="nameAskTitle" open={ask != null} onClose={close}>
			{shown != null && (
				<>
					<p className="lead guidance">{shown.lead}</p>
					<ErrorBoundary part={nameAskTitle}>
						<Suspense fallback={<LoadingSurface what={nameAskTitle} layout="pane" />}>
							<NameForm key={`${shown.directory} ${shown.lead}`} ask={shown} />
						</Suspense>
					</ErrorBoundary>
				</>
			)}
		</Submodal>
	);
}
