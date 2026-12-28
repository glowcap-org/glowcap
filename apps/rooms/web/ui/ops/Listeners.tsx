// The listeners pane of the Operations page, drawn only while this tab
// holds the capability (the Capabilities toggle is how it is taken).
//
// The pane knows nothing about transports: the server's own list carries
// each seat's name, description, reference page, live state, and the knobs
// its `up` accepts, so one row template renders whatever the server offers.
// The server admits one live listener per transport, and the switch is the
// whole verb: on brings that listener up with whatever knob fields the
// reader filled in, off takes it down. A seat that is up carries its
// copyable locator, the line an operator hands to whoever should dial it. A
// seat that is down draws one labeled field per knob, each blank field
// meaning the default the server's own hint names. The listener serving this
// very page wears a teal mark and a disabled switch, because taking it down
// would cut off the page and the admin session asking. A seat the server
// already knows cannot come up says why and disables the same way. A refusal
// lands in the row that asked, as the server's own sentence.

import { useRef, useState } from "react";
import {
	listenerAbout,
	listenerCopyLocator,
	listenerDownRefused,
	listenerKnobLabel,
	listenerPortRefused,
	listenerServing,
	listenersLead,
	listenerSwitchLabel,
	listenerUpRefused,
	opsListenerServingThisPage,
} from "../../../lib/text/listeners.ts";
import { useRoomsSession } from "../controller/session.ts";
import { CopyField } from "../Copy.tsx";
import { Field } from "../Field.tsx";
import { Said } from "../Said.tsx";
import { Switch } from "../Switch.tsx";
import { identifierField } from "../field.ts";
import { useFocusHeir } from "../focus_heir.ts";
import type { ListenerRow } from "../../../lib/room/client.ts";
import { standingParts } from "../standing_parts.ts";
import { OpsHead } from "./Head.tsx";
import { useFormSave } from "../form_save.ts";
import { Input } from "../Input.tsx";
import { useChangeGroup } from "../commitment.tsx";

/** This page's own relay endpoint, which registers rendezvous peers at
 * `/register` beside it: the natural relay for this server to ride, so a
 * `url` knob the server has no default for starts on it. */
function pageRelayUrl(): string {
	const proto = location.protocol === "https:" ? "wss://" : "ws://";
	return `${proto}${location.host}/relay`;
}

/** Whether the server named a real default for this knob: a hint that is a
 * value gets a blank field meaning it, while an empty hint means the knob
 * has nothing to fall back to. */
function knobStartValue(kind: string, hint: string): string {
	return kind === "url" && hint === "" ? pageRelayUrl() : "";
}

export function ListenersPane({ rows }: { rows: readonly ListenerRow[] | null }) {
	// The modal draws one pane per held capability, so an unheld pane is never
	// asked for; a race with a reconnect's drop draws nothing for the
	// one render before the modal follows.
	if (rows === null) return null;
	return (
		<div className="ops-pane" ref={standingParts}>
			<OpsHead cap="listeners">{listenersLead}</OpsHead>
			<ul id="listenersList" className="entries ops-tiles">
				{rows.map((row) => <Listener key={row.transport} row={row} />)}
			</ul>
		</div>
	);
}

/** One transport's listener: its switch, and the knobs it starts with. */
function Listener({ row }: { row: ListenerRow }) {
	const session = useRoomsSession();
	/** A knob whose value cannot be sent, by name. */
	const [knobRefused, setKnobRefused] = useState<Partial<Record<string, string>>>({});
	/** Edits to the knob fields, by name. An untouched field shows its start
	 * value. */
	const [fields, setFields] = useState<Partial<Record<string, string>>>({});
	/** The values the listener last started with. They stay in their fields for
	 * the next start and are nothing unsaved. */
	const [started, setStarted] = useState<Partial<Record<string, string>>>({});
	/** The words for a refusal of the act last pressed. */
	const refused = useRef(listenerUpRefused);
	const { save: flip, settling } = useFormSave(
		(act: () => Promise<string>) => act(),
		(why) => refused.current(row.transport, why),
	);
	const up = row.id !== null;
	const idle = row.unavailable !== "" && !up;
	// Enter in a knob brings the listener up, and its fields go.
	const kept = useFocusHeir(() => document.getElementById(`listenerSwitch-${row.transport}`));

	useChangeGroup(null, {
		// A knob counts while its listener is down, where its field is drawn.
		dirty: !up && row.takes.some((knob) => {
			const typed = fields[knob.name];
			return typed !== undefined && typed !== (started[knob.name] ?? knobStartValue(knob.kind, knob.hint));
		}),
		discard: () => {
			setFields(started);
			setKnobRefused({});
			flip.clear();
		},
		settling,
	});

	const fieldValue = ({ name, kind, hint }: ListenerRow["takes"][number]): string =>
		fields[name] ?? knobStartValue(kind, hint);

	const press = () => {
		if (flip.busy) return;
		flip.clear();
		// The id the row carried when this was pressed, not whatever a later
		// refresh puts there.
		const id = row.id;
		refused.current = id === null ? listenerUpRefused : listenerDownRefused;
		if (id !== null) return void flip.run(() => session.listenerDown(id));
		// Collect the filled knobs; a blank field is the server's own default.
		const options: Record<string, string | number> = {};
		for (const knob of row.takes) {
			const value = fieldValue(knob);
			if (value === "") continue;
			if (knob.kind === "port") {
				const port = value.trim() === "" ? NaN : Number(value);
				if (!Number.isInteger(port) || port < 0 || port > 65535) {
					setKnobRefused((prior) => ({
						...prior,
						[knob.name]: listenerPortRefused(knob.name),
					}));
					document.getElementById(`listenerOpt-${row.transport}-${knob.name}`)?.focus();
					return;
				}
				options[knob.name] = port;
			} else {
				options[knob.name] = value;
			}
		}
		const sent = Object.fromEntries(row.takes.map((knob) => [knob.name, fieldValue(knob)]));
		void flip.run(async () => {
			const why = await session.listenerUp(
				row.transport,
				Object.keys(options).length === 0 ? undefined : options,
			);
			if (why === "") setStarted(sent);
			return why;
		});
	};

	return (
		<li
			className="entry well"
			data-transport={row.transport}
			data-up={String(up)}
			data-idle={idle ? "true" : undefined}
		>
			<div className="entry-head">
				<span className="entry-name" id={`listenerName-${row.transport}`}>
					{row.transport}
				</span>
				{
					/* The serving listener carries this very page (and the
					   admin session with it), so its switch is disabled and
					   the mark says why an off is not on offer. */
				}
				{row.serving && <span className="ops-serving" data-serving="true">{listenerServing}</span>}
				<Switch
					id={`listenerSwitch-${row.transport}`}
					checked={up}
					label={listenerSwitchLabel(row.transport)}
					disabled={row.serving || idle}
					busy={flip.busy}
					onClick={press}
				/>
			</div>
			<p className="hint guidance">
				{row.description}
				{row.reference !== "" && (
					<>
						{" "}
						<a href={row.reference} target="_blank" rel="noreferrer">
							{listenerAbout(row.referenceName)}
						</a>
					</>
				)}
			</p>
			{row.serving && <p className="hint">{opsListenerServingThisPage}</p>}
			{idle && <p className="hint">{row.unavailable}</p>}
			{up && row.locator !== null && (
				<CopyField
					text={row.locator}
					label={listenerCopyLocator(row.transport)}
				/>
			)}
			{!up && !idle && row.takes.map((knob) => (
				<Field
					key={knob.name}
					id={`listenerOpt-${row.transport}-${knob.name}`}
					label={knob.name}
					layout="inline"
					width={knob.kind === "port" ? "short" : "medium"}
					said={knobRefused[knob.name]}
				>
					{(wiring) => (
						<Input
							id={wiring.id}
							type="text"
							inputMode={knob.kind === "port" ? "numeric" : knob.kind === "url" ? "url" : "text"}
							enterKeyHint="go"
							value={fieldValue(knob)}
							busy={flip.busy}
							placeholder={knob.hint}
							onChange={(event) => {
								const typed = event.target.value;
								setFields((prior) => ({ ...prior, [knob.name]: typed }));
								setKnobRefused((prior) => ({ ...prior, [knob.name]: undefined }));
								flip.clear();
							}}
							// Enter in a knob brings the listener up, as the switch does.
							onKeyDown={(event) => {
								if (event.key !== "Enter" || event.nativeEvent.isComposing) return;
								event.preventDefault();
								press();
							}}
							aria-describedby={wiring.describedBy}
							aria-invalid={wiring.invalid}
							{...kept.from(null)}
							{...identifierField}
							aria-label={listenerKnobLabel(knob.name, row.transport)}
						/>
					)}
				</Field>
			))}
			{flip.why !== "" && <Said id={`listenerWhy-${row.transport}`} kind="failure">{flip.why}</Said>}
		</li>
	);
}
