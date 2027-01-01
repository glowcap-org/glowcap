// A card that asks for one pasted link: another session, somebody's access, or
// an archive peer. The caller owns the link and what taking it does, so both
// outlast the card.
import type { ReactNode } from "react";
import { sturdyrefPlaceholder } from "../../../lib/text/controls.ts";
import { Button } from "../controls/Button.tsx";
import { Field } from "../controls/Field.tsx";
import { addressField } from "../behavior/field.ts";
import { Input } from "../controls/Input.tsx";
import { useCloseForm } from "../behavior/commitment.tsx";
import { Submodal } from "../controls/Submodal.tsx";

export function LinkCard(
	{
		title,
		titleId,
		className,
		lead,
		group,
		open,
		onClose,
		onExited,
		formId,
		id,
		commitId,
		label,
		hint,
		commit,
		link,
		onLink,
		save,
		onTake,
		note,
		children,
	}: {
		title: string;
		titleId: string;
		className: string;
		lead: string;
		/** The changes closing the card asks about. */
		group: string;
		open: boolean;
		onClose(): void;
		onExited?(): void;
		formId?: string;
		id: string;
		commitId?: string;
		label: string;
		hint: string;
		commit: string;
		link: string;
		/** The link was edited, so what was said about the last one is over. */
		onLink(link: string): void;
		save: { readonly busy: boolean; readonly why: string };
		onTake(): void;
		/** Said between the field and the button. */
		note?: ReactNode;
		children?: ReactNode;
	},
) {
	const close = useCloseForm(group, onClose);
	return (
		<Submodal
			title={title}
			titleId={titleId}
			className={className}
			open={open}
			onExited={onExited}
			onClose={close}
		>
			<p className="lead guidance">{lead}</p>
			<form
				id={formId}
				className="group well"
				onSubmit={(event) => {
					event.preventDefault();
					onTake();
				}}
			>
				<Field id={id} label={label} hint={hint} said={save.why}>
					{(wiring) => (
						<Input
							id={wiring.id}
							{...addressField}
							value={link}
							busy={save.busy}
							placeholder={sturdyrefPlaceholder}
							aria-describedby={wiring.describedBy}
							aria-invalid={wiring.invalid}
							onChange={(event) => onLink(event.currentTarget.value)}
						/>
					)}
				</Field>
				{note}
				<div className="actions" data-fill>
					<Button id={commitId} type="submit" size="large" busy={save.busy} disabled={link.trim() === ""}>
						{commit}
					</Button>
				</div>
				{children}
			</form>
		</Submodal>
	);
}
