// A card's form for one pasted link: the field, what was refused about it, and
// the button that takes it. The card owns the link and what taking it does.
import type { ReactNode } from "react";
import { sturdyrefPlaceholder } from "../../../lib/text/controls.ts";
import { Button } from "../controls/Button.tsx";
import { Field } from "../controls/Field.tsx";
import { addressField } from "../behavior/field.ts";
import { Input } from "../controls/Input.tsx";

export function LinkForm({ formId, id, commitId, label, hint, commit, link, onLink, save, onTake, note, children }: {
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
}) {
	return (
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
	);
}
