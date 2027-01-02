// One saved operations-capability bundle, projected as switches or text.

import { useLayoutEffect, useRef } from "react";
import { Button } from "../controls/Button.tsx";
import {
	capabilitySetDiscard,
	capabilitySetEditUri,
	capabilitySetInclude,
	capabilitySetPlaceholder,
	capabilitySetRetry,
	capabilitySetSave,
	capabilitySetTitle,
	holdingsEditAsControls,
	holdingsEditAsText,
} from "../../../lib/text/holdings.ts";
import { holdingsSetChanged } from "../../../lib/text/operation_answers.ts";
import { partTryAgain } from "../../../lib/text/page.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { IconButton } from "../controls/IconButton.tsx";
import { OPERATIONS_CAPABILITIES } from "../../../lib/generated/application_data.ts";
import { OPS_CATALOG } from "../state/operations/catalog.ts";
import { formatOpsBundle, opsBundleReady, parseOpsBundleDraft } from "../state/operations/bundle.ts";
import { Switch } from "../controls/Switch.tsx";
import { Refusal } from "../controls/Refusal.tsx";
import { Said } from "../controls/Said.tsx";
import { Textarea } from "../controls/Textarea.tsx";
import { useCapabilitySetModel } from "./CapabilitySetModel.tsx";
import { CapabilityValueEditor } from "./CapabilityValueEditor.tsx";
import { useServerGate } from "../state/use_state.ts";
import { linkNeedsServer } from "../rust/application.ts";
import { serverNeedAddress } from "../../../lib/text/session.ts";

function draftOf({ mode, draft, text }: ReturnType<typeof useCapabilitySetModel>) {
	const bundle = mode === "controls" ? draft : parseOpsBundleDraft(text);
	if (bundle.size > 0 && !opsBundleReady(bundle)) throw new LocalRefusal("capability-set-incomplete");
	return bundle;
}
export function CapabilitySetForm() {
	const model = useCapabilitySetModel();
	const serverGate = useServerGate();
	const { showForm, mode, text, setMode, setText } = model;
	useLayoutEffect(showForm, [showForm]);
	// Save and Discard switch off when nothing is left to save. The one that
	// held focus hands it to the control that edits the links.
	const actions = useRef<HTMLDivElement>(null);
	useLayoutEffect(() => {
		const active = document.activeElement;
		if (active instanceof HTMLButtonElement && active.disabled && actions.current?.contains(active)) {
			document.querySelector<HTMLElement>("#opsCapabilitySetEditText, #opsCapabilitySetEditControls")?.focus();
		}
	});

	const showText = () => {
		setText(formatOpsBundle(model.draft));
		model.setError("");
		setMode("text");
	};
	const withDraft = (apply: (draft: typeof model.draft) => void) => {
		try {
			const draft = draftOf(model);
			apply(draft);
		} catch (cause) {
			model.setError(refusalText(cause));
		}
	};
	const showControls = () =>
		withDraft((parsed) => {
			model.setDraft(parsed);
			model.setError("");
			setMode("controls");
		});
	const save = () =>
		withDraft((wanted) => {
			// A capability whose address needs a server must have one before committing.
			if ([...wanted.values()].some(linkNeedsServer) && serverGate(serverNeedAddress) == null) return;
			void model.commit(wanted);
		});
	const dirty = model.dirty;
	const actionable = dirty || model.retryPending;

	return (
		<>
			<form
				id="opsCapabilitySetForm"
				className="group"
				onSubmit={(event) => {
					event.preventDefault();
					save();
				}}
			>
				<div className="capability-set-head">
					<p className="field-label" id="opsCapabilitySetLabel">{capabilitySetTitle}</p>
					<IconButton
						id={mode === "controls" ? "opsCapabilitySetEditText" : "opsCapabilitySetEditControls"}
						icon={mode === "controls" ? "pencil" : "check"}
						label={mode === "controls" ? holdingsEditAsText : holdingsEditAsControls}
						size="small"
						variant="ghost"
						disabled={model.busy || !model.loaded}
						onClick={mode === "controls" ? showText : showControls}
					/>
				</div>
				{mode === "text"
					? (
						<Textarea
							id="opsCapabilitySet"
							className="capability-set-text"
							rows={6}
							value={text}
							busy={model.busy}
							disabled={!model.loaded}
							aria-labelledby="opsCapabilitySetLabel"
							aria-invalid={model.errors.length > 0 || undefined}
							onChange={(event) => {
								setText(event.currentTarget.value);
								model.setError("");
							}}
							placeholder={capabilitySetPlaceholder}
							spellCheck={false}
						/>
					)
					: (
						<div className="capability-set-controls" role="group" aria-labelledby="opsCapabilitySetLabel">
							{OPERATIONS_CAPABILITIES.map((capability) => {
								const enabled = model.draft.has(capability);
								const face = OPS_CATALOG[capability];
								return (
									<div className="capability-set-row" key={capability}>
										<div className="switch-row">
											<div className="capability-set-label">
												<p className="group-label" id={`opsCapabilitySet-${capability}-label`}>
													{face.short}
												</p>
												<span className="capability-set-edit-slot">
													{enabled && (
														<IconButton
															icon="pencil"
															label={capabilitySetEditUri(face.short)}
															size="small"
															variant="ghost"
															disabled={model.busy}
															onClick={() => model.edit(capability)}
														/>
													)}
												</span>
											</div>
											{/* A set still being read has no choice to show yet. */}
											{model.loaded && (
												<Switch
													id={face.toggleId}
													checked={enabled}
													label={capabilitySetInclude(face.short)}
													aria-labelledby={`opsCapabilitySet-${capability}-label`}
													aria-describedby={`opsCapabilitySet-${capability}-hint`}
													disabled={model.busy}
													onClick={() => {
														if (!enabled) {
															model.edit(capability);
															return;
														}
														const next = new Map(model.draft);
														next.delete(capability);
														model.setDraft(next);
														model.setError("");
													}}
												/>
											)}
										</div>
										<p className="hint guidance" id={`opsCapabilitySet-${capability}-hint`}>
											{face.lead}
										</p>
									</div>
								);
							})}
						</div>
					)}
				<div className="actions" ref={actions}>
					<Button
						id="opsCapabilitySetDiscard"
						type="button"
						variant="quiet"
						disabled={!dirty || model.busy}
						onClick={model.discard}
					>
						{capabilitySetDiscard}
					</Button>
					<Button
						id="opsCapabilitySetSave"
						type="submit"
						busy={model.busy}
						disabled={!actionable || !model.loaded}
					>
						{model.retryPending ? capabilitySetRetry : capabilitySetSave}
					</Button>
				</div>
				{model.unread !== "" && (
					<Refusal id="opsCapabilitySetUnread" said={model.unread}>
						<Button
							id="opsCapabilitySetReread"
							type="button"
							variant="quiet"
							busy={model.rereading}
							disabled={model.busy}
							onClick={model.reread}
						>
							{partTryAgain}
						</Button>
					</Refusal>
				)}
				{model.notice === holdingsSetChanged
					? <Said kind="warning">{model.notice}</Said>
					: model.notice !== "" && <Said id="opsCapabilitySetSaved" kind="success">{model.notice}</Said>}
				{model.errors.length > 0 && (
					<div className="capability-set-errors">
						{model.errors.map((error) => <Said key={error} kind="failure">{error}</Said>)}
					</div>
				)}
			</form>
			<CapabilityValueEditor />
		</>
	);
}
