// The card that manages one held access. Everything it shows and changes is
// its form's (`SessionGrantForm.tsx`), which loads as the card opens.
import type { DescribedControl } from "../session/access/held_control.ts";
import { arriving, kept } from "../behavior/lazy.ts";
import { useCloseForm } from "../behavior/commitment.tsx";
import { LatePart } from "../controls/Loading.tsx";
import { Submodal } from "../controls/Submodal.tsx";
import { controlName } from "./control_facts.ts";

export const loadGrantForm = kept(() => import("./SessionGrantForm.tsx"));

const SessionGrantForm = arriving(loadGrantForm, (module) => module.SessionGrantForm);

export function SessionGrantEditModal({ control, open, onClose, onExited }: {
	control: DescribedControl;
	open: boolean;
	onClose(): void;
	onExited?(): void;
}) {
	const title = controlName(control);
	const group = `session-control-${control.id}`;
	const close = useCloseForm(group, onClose);
	return (
		<Submodal
			title={title}
			titleId="sessionGrantEditTitle"
			className="session-grant-edit-modal"
			open={open}
			onExited={onExited}
			onClose={close}
		>
			<LatePart what={title}>
				<SessionGrantForm control={control} group={group} open={open} onClose={onClose} />
			</LatePart>
		</Submodal>
	);
}
