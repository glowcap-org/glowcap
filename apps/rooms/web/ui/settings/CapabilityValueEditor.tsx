import { useEffectEvent, useLayoutEffect, useRef, useState } from "react";
import {
	capabilitySetMintedSaid,
	capabilitySetSaveTo,
	capabilitySetUriRefused,
	capabilityUriLabel,
} from "../../../lib/text/holdings.ts";
import type { OperationsCapability } from "../../../lib/generated/application_data.ts";
import { Button } from "../controls/Button.tsx";
import { useChangeGroup, useCommitments } from "../behavior/commitment.tsx";
import { Field } from "../controls/Field.tsx";
import { addressField } from "../behavior/field.ts";
import { Input } from "../controls/Input.tsx";
import { useHeldModal, useModalDialog } from "../behavior/modal.ts";
import { ModalForm } from "../controls/ModalCard.tsx";
import { ModalHead } from "../controls/ModalHead.tsx";
import { opsBundleReady } from "../state/operations/bundle.ts";
import { OPS_CATALOG } from "../state/operations/catalog.ts";
import { useCapabilitySetModel } from "./CapabilitySetModel.tsx";

/** The card for one capability's URI. Drawn inside Settings, beside
 * the form that opens it, so it stacks over Settings the way the other
 * settings cards do instead of standing in its place. */
export function CapabilityValueEditor() {
	const { editing: capability, draft, stopEditing, saveValue } = useCapabilitySetModel();
	const commitments = useCommitments();
	const open = capability != null;
	const [showing, setShowing] = useState<OperationsCapability>(capability ?? "listeners");
	const [uri, setUri] = useState("");
	const [why, setWhy] = useState("");
	const dialog = useRef<HTMLDialogElement>(null);
	const field = useRef<HTMLInputElement>(null);
	const { held, onExited } = useHeldModal(open);
	// The field starts from the draft when the card opens. A draft read again
	// under the open card leaves what is being typed.
	const initialUri = useEffectEvent((key: OperationsCapability) => draft.get(key) ?? "");
	useLayoutEffect(() => {
		if (capability == null) return;
		setShowing(capability);
		setUri(initialUri(capability));
		setWhy("");
	}, [capability]);
	useChangeGroup("settings-capability-value", {
		dirty: open && uri !== (draft.get(showing) ?? ""),
		discard: () => {
			setUri(draft.get(showing) ?? "");
			setWhy("");
		},
	});
	const requestClose = () => commitments.request(stopEditing, { only: ["settings-capability-value"] });
	useModalDialog(dialog, requestClose, field, open, onExited);
	if (!held) return null;
	const face = OPS_CATALOG[showing];
	const save = () => {
		if (!opsBundleReady(new Map([[showing, uri]]))) {
			setWhy(capabilitySetUriRefused);
			return;
		}
		saveValue(showing, uri);
	};
	return (
		<dialog ref={dialog} className="modal" aria-labelledby="capabilityValueTitle">
			<ModalForm
				onSubmit={(event) => {
					event.preventDefault();
					save();
				}}
			>
				<div className="modal-body">
					<ModalHead
						titleId="capabilityValueTitle"
						title={face.label}
						closeId="capabilityValueClose"
						onClose={requestClose}
					/>
					<p className="lead guidance">{face.lead}</p>
					<div className="group well">
						<Field
							id="capabilityValueUri"
							label={capabilityUriLabel}
							hint={capabilitySetMintedSaid(face.flag)}
							said={why}
						>
							{(wiring) => (
								<Input
									ref={field}
									id={wiring.id}
									value={uri}
									{...addressField}
									aria-describedby={wiring.describedBy}
									aria-invalid={wiring.invalid}
									onChange={(event) => {
										setUri(event.currentTarget.value);
										setWhy("");
									}}
								/>
							)}
						</Field>
					</div>
					<div className="actions" data-fill>
						<Button type="submit" size="large">{capabilitySetSaveTo}</Button>
					</div>
				</div>
			</ModalForm>
		</dialog>
	);
}
