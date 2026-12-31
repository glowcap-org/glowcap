// Draw one declared bridge form and hand its submission back.
//
// This is the rendering core an identity form and a gateway's connection and
// lease forms all share: a bridge declares fields and actions, and this draws
// them and splits a submission by the form's own declaration. It knows no
// service. The owner decides what a pressed action does. This only collects
// what a reader typed and refuses a required field left empty.

import { TextLine } from "../controls/TextLine.tsx";
import { type ReactNode, useEffect, useEffectEvent, useRef, useState } from "react";
import { Button, type ButtonVariant } from "../controls/Button.tsx";
import { WorkingAction } from "../controls/WorkingAction.tsx";
import { Checkbox } from "../controls/Checkbox.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { Field } from "../controls/Field.tsx";
import { identifierField } from "../behavior/field.ts";
import { Said } from "../controls/Said.tsx";
import { Switch } from "../controls/Switch.tsx";
import type {
	BridgeAction,
	BridgeField,
	BridgeForm,
	BridgeSecretField,
	BridgeTextField,
	BridgeToggleField,
} from "../../../lib/bridge/form.ts";
import {
	type BridgeEntries,
	bridgeFormFields,
	bridgeFormSubmission,
	declaredBridgeEntries,
	refreshBridgeAnswers,
	refreshBridgeToggles,
	sameBridgeEntries,
	withoutBridgeSecrets,
} from "../rooms/bridge_form.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { secretPromise } from "../../../lib/text/page.ts";
import { Input } from "../controls/Input.tsx";
import { useChangeGroup, useCommitSettling } from "../behavior/commitment.tsx";
import { useSayLate } from "../behavior/late_refusal.ts";
import {
	fieldOptional,
	fieldRequired,
	fieldRequiredNamed,
	pressRefused,
	secretNotKept,
} from "../../../lib/text/controls.ts";

function prefixed(prefix: string | undefined, input: ReactNode): ReactNode {
	if (prefix == null) return input;
	return (
		<div className="field-prefixed">
			<span aria-hidden="true">{prefix}</span>
			{input}
		</div>
	);
}

function LeafField(
	{ idPrefix, field, value, off, held, wanted, unkept, bare = false, onChange }: {
		idPrefix: string;
		/** A refused send emptied the secrets its reader had typed. */
		unkept: boolean;
		/** The form was sent without this required answer. */
		wanted: boolean;
		field: BridgeTextField | BridgeSecretField;
		value: string;
		off: boolean;
		/** The form's submit is in flight: the field keeps the keyboard and
		 * holds its text, because Enter in it is the submit. `off` applies only
		 * while it is not. */
		held: boolean;
		/** Draw only the control, its label carried by the row it sits in. For a
		 * one-line form (a lease's channel beside its Join) a stacked label would
		 * be a second line the row exists to avoid. */
		bare?: boolean;
		onChange: (value: string) => void;
	},
) {
	const secret = field.kind === "secret";
	const hint = secret ? (field.hint == null ? secretPromise : `${field.hint} ${secretPromise}`) : field.hint;
	const prefix = field.kind === "text" ? field.prefix : undefined;
	const control = (id: string, describedBy?: string) => (
		<Input
			id={id}
			name={`${idPrefix}-${field.id}`}
			type={secret ? "password" : "text"}
			value={value}
			placeholder={field.placeholder}
			busy={held}
			disabled={off}
			{...identifierField}
			aria-label={bare ? field.label : undefined}
			aria-describedby={describedBy}
			aria-invalid={wanted || undefined}
			aria-required={field.required || undefined}
			onChange={(event) => onChange(event.currentTarget.value)}
		/>
	);
	// A field in a row has no line of its own, so the form's line says it.
	if (bare) return prefixed(prefix, control(`${idPrefix}-${field.id}`, wanted ? `${idPrefix}Why` : undefined));
	return (
		<Field
			id={`${idPrefix}-${field.id}`}
			label={field.label}
			optional={field.required ? undefined : fieldOptional}
			hint={hint}
			said={wanted ? fieldRequired : unkept && secret ? secretNotKept : undefined}
		>
			{(wiring) => prefixed(prefix, control(wiring.id, wiring.describedBy))}
		</Field>
	);
}

/** Render `form` and call `onAct` with the pressed action's split submission.
 * `idPrefix` namespaces the field dom ids so more than one form can share a
 * surface. `onAct` resolves with a refusal to show, or "" when it succeeded.
 * An action declaring `confirm` opens its second step before it runs, whatever
 * its tone: the declaration decides, not the button that carried it. */
export function BridgeFormView(
	{ form, seat, idPrefix, connected, resetOnDone = false, layout = "stack", group = null, onAct }: {
		form: BridgeForm;
		/** The seat a member's own form speaks for. Secrets typed for one seat are
		 * dropped when it changes or ends, and the other entries stay. */
		seat?: string;
		idPrefix: string;
		connected: boolean;
		/** Clear the fields after an action that succeeds, for a form that opens
		 * something new rather than editing a standing identity. */
		resetOnDone?: boolean;
		/** How the form is laid out. A wide surface (the operations pane's
		 * connection form) packs its fields into a `grid` with a footer. A short
		 * one-field-and-act form (a lease's channel beside Join) is a single `row`.
		 * Everything else `stack`s. It is where the form is drawn, not what it asks,
		 * so it is the caller's choice rather than the bridge's. */
		layout?: "stack" | "grid" | "row";
		/** What the form is asked about by, on a card that asks before it closes
		 * over one. Null for a form on the page itself. */
		group?: string | null;
		onAct: (
			action: string,
			answers: Record<string, string>,
			secrets: Record<string, string>,
		) => Promise<string>;
	},
) {
	/** The entries the bridge already has: what it declared, or what it last took. */
	const [held, setHeld] = useState(() => declaredBridgeEntries(form));
	const [values, setValues] = useState<Record<string, string>>(held.values);
	const [toggles, setToggles] = useState(held.toggles);
	const edited = !sameBridgeEntries({ values, toggles }, held);
	const open = (entries: BridgeEntries) => {
		setHeld(entries);
		setValues(entries.values);
		setToggles(entries.toggles);
	};
	const commit = useCommitSettling();
	useChangeGroup(group, { dirty: edited, discard: () => open(held), settling: commit.current });
	const [why, setWhy] = useState("");
	/** The required field a send stopped at, until the reader answers it. The
	 * button stays live, so a press says what is missing instead of doing
	 * nothing. */
	const [stoppedAt, setStoppedAt] = useState<string | null>(null);
	/** The secrets a send cleared after their reader typed them, until it
	 * succeeds or they type again. */
	const [unkept, setUnkept] = useState<readonly string[]>([]);
	const setAnswer = (id: string, value: string) => {
		// The last answer was about the entries as they were.
		setWhy("");
		setUnkept((cleared) => cleared.filter((secret) => secret !== id));
		setStoppedAt(null);
		setValues((current) => ({ ...current, [id]: value }));
	};
	const setToggle = (id: string, on: boolean) => {
		setWhy("");
		setStoppedAt(null);
		setToggles((current) => {
			const next = new Set(current);
			if (on) next.add(id);
			else next.delete(id);
			return next;
		});
	};
	const [working, setWorking] = useState<string | null>(null);
	const [confirming, setConfirming] = useState<string | null>(null);
	const sayLate = useSayLate();
	const request = useRef(0);
	/** The send its reader stopped, whose refusal is what they asked for. */
	const stopped = useRef(0);
	const [stopping, setStopping] = useState(false);
	useEffect(() => () => {
		request.current += 1;
	}, []);

	// A newly declared form re-seeds what the bridge already knows and drops a
	// half-finished confirmation from the last state, while what the reader is
	// mid-typing stays theirs. Owners re-fetch a form when its state moves (a
	// seat change, a snapshot refresh), so sameness is judged by content: a
	// fresh object carrying the same declaration is the same form, and the
	// comparison runs only when the object changes, never per keystroke. An act
	// in flight still answers here, since its own effect is often what moved the
	// form. What a refused send said stays too, with the secrets it emptied: the
	// bridge restoring the earlier identity is what declares the form again.
	const seeded = useRef(form);
	const reseed = useEffectEvent((previous: BridgeForm) => {
		const declared = declaredBridgeEntries(form);
		if (!edited) return open(declared);
		setHeld(declared);
		setValues((current) => refreshBridgeAnswers(previous, form, current));
		setToggles((current) => refreshBridgeToggles(previous, form, current));
	});
	useEffect(() => {
		const previous = seeded.current;
		if (previous === form || JSON.stringify(previous) === JSON.stringify(form)) return;
		seeded.current = form;
		setConfirming(null);
		setStoppedAt(null);
		reseed(previous);
	}, [form]);

	const [typedFor, setTypedFor] = useState(seat);
	if (typedFor !== seat) {
		setTypedFor(seat);
		setValues(withoutBridgeSecrets(form, values));
	}

	const off = !connected || working !== null;
	const missing = bridgeFormFields(form).find((field) => {
		if (field.kind === "toggle" || !field.required) return false;
		const revealedBy = form.fields.find((toggle) =>
			toggle.kind === "toggle" && toggle.reveals.some((leaf) => leaf.id === field.id)
		);
		if (revealedBy != null && !toggles.has(revealedBy.id)) return false;
		return (values[field.id] ?? "") === "";
	});
	const wanted = (id: string) => stoppedAt === id;

	const act = (action: BridgeAction) => {
		const own = ++request.current;
		setConfirming(null);
		const submission = bridgeFormSubmission(form, action, values, toggles);
		if ("why" in submission) {
			setWhy(submission.why);
			return;
		}
		// Only the primary action sends the entries. Any other leaves them, saved
		// or not, as they stand. No secret outlasts either.
		const submits = action.tone === "primary";
		const sent = withoutBridgeSecrets(form, values);
		setValues(sent);
		const cleared = Object.keys(values).filter((id) => values[id] !== sent[id]);
		const dropped = [...new Set([...unkept, ...cleared])];
		setUnkept(dropped);
		const asked = seeded.current;
		if (submits) commit.begin();
		setWorking(action.id);
		setWhy("");
		void Promise.resolve().then(() => onAct(action.id, submission.answers, submission.secrets))
			.catch(refusalText)
			.then((refused) => {
				if (refused !== "" && stopped.current === own) return finishStopped(own);
				sayLate(refused, (why) => pressRefused(action.label, why));
				if (request.current !== own) return;
				// It is answered, so there is nothing left to stop.
				stopped.current = 0;
				setStopping(false);
				// A stacked secret field says it was emptied. A field in a row has
				// no line of its own, so the form's line says it.
				if (refused === "") setUnkept(submits ? [] : unkept);
				setWhy(
					refused !== "" && dropped.length > 0 && layout === "row" ? `${refused} ${secretNotKept}` : refused,
				);
				commit.finish(refused !== "");
				if (refused !== "" || !submits) return;
				if (resetOnDone || seeded.current !== asked) open(declaredBridgeEntries(seeded.current));
				else setHeld({ values: sent, toggles });
			})
			.finally(() => {
				if (request.current === own) setWorking(null);
			});
	};
	const finishStopped = (own: number) => {
		if (request.current !== own) return;
		request.current += 1;
		setStopping(false);
		setWorking(null);
		commit.finish(true);
	};
	/** Stop the send under way, with the act the bridge declares for that. */
	const stop = (action: BridgeAction) => {
		const own = request.current;
		stopped.current = own;
		setStopping(true);
		void Promise.resolve().then(() => onAct(action.id, {}, {}))
			.catch(refusalText)
			.then((refused) => {
				if (stopped.current !== own) return;
				if (refused === "") return finishStopped(own);
				sayLate(refused, (why) => pressRefused(action.label, why));
				if (request.current !== own) return;
				stopped.current = 0;
				setStopping(false);
				setWhy(refused);
			});
	};

	const primary = form.actions.find((action) => action.tone === "primary");
	const submitting = working !== null && working === primary?.id;
	// While the send runs, what stops it stands on its busy button rather than
	// beside it.
	const way = form.actions.find((action) => action.id === primary?.stop?.id);
	// The declaration decides whether an act runs now or opens its second step;
	// the tone only picks the button, so Enter on a confirmed primary confirms.
	const press = (action: BridgeAction) => {
		if (action.confirm != null) setConfirming(action.id);
		else act(action);
	};
	const renderToggle = (field: BridgeToggleField) => (
		<div key={field.id} className="group">
			<label className="check-row">
				<Checkbox
					id={`${idPrefix}-${field.id}`}
					checked={toggles.has(field.id)}
					busy={submitting}
					disabled={off}
					onChange={(event) => setToggle(field.id, event.target.checked)}
				/>
				<span>{field.label}</span>
			</label>
			{toggles.has(field.id) && field.reveals.map((leaf) => (
				<LeafField
					key={leaf.id}
					idPrefix={idPrefix}
					field={leaf}
					value={values[leaf.id] ?? ""}
					off={off}
					held={submitting}
					wanted={wanted(leaf.id)}
					unkept={working === null && unkept.includes(leaf.id)}
					onChange={(value) => setAnswer(leaf.id, value)}
				/>
			))}
		</div>
	);
	const renderLeaf = (field: BridgeTextField | BridgeSecretField) => (
		<LeafField
			key={field.id}
			idPrefix={idPrefix}
			field={field}
			value={values[field.id] ?? ""}
			off={off}
			held={submitting}
			wanted={wanted(field.id)}
			unkept={working === null && unkept.includes(field.id)}
			bare={layout === "row"}
			onChange={(value) => setAnswer(field.id, value)}
		/>
	);
	const pending = form.actions.find((action) => action.id === confirming && action.confirm != null);
	const actions = pending?.confirm != null
		? (
			<Confirm
				label={pending.label}
				say={pending.confirm.say}
				keep={pending.confirm.keep}
				commit={pending.confirm.commit}
				busy={working === pending.id}
				commitId={`${idPrefix}Confirm-${pending.id}`}
				onKeep={() => setConfirming(null)}
				onCommit={() => act(pending)}
			/>
		)
		: (
			<div className="actions">
				{form.actions.map((action) => {
					if (submitting && action === way) return null;
					const own = {
						id: `${idPrefix}Act-${action.id}`,
						busy: working === action.id,
						disabled: off,
						children: working === action.id ? action.busyLabel : action.label,
					};
					return action === primary && action.stop != null
						? (
							<WorkingAction
								key={action.id}
								{...own}
								type="submit"
								stopId={`${idPrefix}Stop`}
								stopLabel={action.stop.label}
								onStop={way == null || stopping ? undefined : () => stop(way)}
							/>
						)
						: (
							<Button
								key={action.id}
								{...own}
								variant={action.tone as ButtonVariant}
								type={action.tone === "primary" ? "submit" : "button"}
								onClick={action.tone === "primary" ? undefined : () => press(action)}
							/>
						);
				})}
			</div>
		);
	// On a wide grid a reveal-less toggle is a footer control beside the action,
	// the way IRC's TLS sat next to Open connection, not a field floating on its
	// own line. A disclosure toggle keeps its place in the field flow so its
	// revealed fields follow it.
	const inFooter = (field: BridgeField): boolean =>
		layout === "grid" && field.kind === "toggle" && field.reveals.length === 0;
	const footerToggles = form.fields.filter(inFooter);
	return (
		<form
			className={layout === "grid" ? "group bridge-form-grid" : layout === "row" ? "bridge-form-row" : "group"}
			aria-busy={working !== null}
			aria-label={form.title}
			onSubmit={(event) => {
				event.preventDefault();
				if (primary == null || off) return;
				setStoppedAt(missing?.id ?? null);
				if (missing == null) return press(primary);
				if (layout === "row") setWhy(fieldRequiredNamed(missing.label));
				event.currentTarget.querySelector<HTMLElement>(`[id="${idPrefix}-${missing.id}"]`)?.focus();
			}}
		>
			{form.fields.map((field) =>
				inFooter(field) ? null : field.kind === "toggle" ? renderToggle(field) : renderLeaf(field)
			)}
			{footerToggles.length > 0
				? (
					<div className="bridge-form-foot">
						{footerToggles.map((field) => (
							<div key={field.id} className="switch-row">
								<p className="group-label" id={`${idPrefix}-${field.id}-label`}>{field.label}</p>
								<Switch
									id={`${idPrefix}-${field.id}`}
									checked={toggles.has(field.id)}
									label={field.label}
									aria-labelledby={`${idPrefix}-${field.id}-label`}
									disabled={off}
									onClick={() => setToggle(field.id, !toggles.has(field.id))}
								/>
							</div>
						))}
						{form.said !== "" && <TextLine reveal>{form.said}</TextLine>}
						{actions}
					</div>
				)
				: actions}
			{why !== "" && <Said id={`${idPrefix}Why`} kind="failure">{why}</Said>}
		</form>
	);
}
