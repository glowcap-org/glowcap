// The question an act raises when the directory it is for has no name for its
// reader. It opens over the page they are on, so they keep their place, and
// the act goes on once the name is taken.

import { nameAskTitle } from "../../../lib/text/join.ts";
import { NameForm } from "./NameForm.tsx";
import { useCloseForm } from "../behavior/commitment.tsx";
import { useRoomsState } from "../state/use_state.ts";
import { useLast } from "../behavior/modal.ts";
import { NAME_ASK_GROUP } from "../behavior/change_groups.ts";
import { Submodal } from "../controls/Submodal.tsx";

export function NameAsk() {
	const ask = useRoomsState((state) => state.nameAsk);
	const shown = useLast(ask);
	const close = useCloseForm(NAME_ASK_GROUP, () => ask?.dismissed());
	return (
		<Submodal title={nameAskTitle} titleId="nameAskTitle" open={ask != null} onClose={close}>
			{shown != null && (
				<>
					<p className="lead guidance">{shown.lead}</p>
					<NameForm key={`${shown.directory} ${shown.lead}`} ask={shown} />
				</>
			)}
		</Submodal>
	);
}
