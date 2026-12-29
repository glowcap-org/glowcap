// The peering pane of the Operations page, drawn only while this tab holds
// the capability (the Capabilities toggle is how it is taken).
//
// Publishing is the pane's one act: pick a room this tab has joined on
// another directory, name it, and it becomes a foreign listing here, shown
// beside the local rooms for anyone on this directory to enter, and reached
// through the source's own identity route when they do. The rows below the
// form are this tab's publications, each with the one revocation its lease
// carries. Revoking removes a room from discovery. References already handed
// out stay live, which the destination decides, not this pane. A tab holding
// no other directory has nothing to offer, and the form says so rather than
// drawing an empty picker.

import { useRef, useState } from "react";
import { useShallow } from "zustand/react/shallow";
import {
	opsPeeringAsLabel,
	opsPeeringRoomLabel,
	peeringAsHint,
	peeringAsPlaceholder,
	peeringFailed,
	peeringFrom,
	peeringLead,
	peeringListedAs,
	peeringNothingToPublish,
	peeringPickRoom,
	peeringPublish,
	peeringPublishedEmpty,
	peeringPublishedTitle,
	peeringPublishing,
	peeringPublishingAction,
	peeringPublishTitle,
	peeringRevoke,
	peeringRevokeAsk,
	peeringRevokeKeep,
	peeringRevokeLabel,
	peeringRevokeSay,
	peeringSourceOption,
	publishRefused,
} from "../../../lib/text/peering.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useRoomsState } from "../hooks.ts";
import { peeringSourcesOf } from "./peering_sources.ts";
import { fieldRequired, revokeRefused } from "../../../lib/text/controls.ts";
import { useAskedAction } from "../late_refusal.ts";
import { useFormSave } from "../form_save.ts";
import { useChangeGroup } from "../commitment.tsx";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { Field } from "../Field.tsx";
import { Said } from "../Said.tsx";
import { identifierField } from "../field.ts";
import type { PeeringSource, PeeringState } from "./capabilities.ts";
import { standingParts } from "../standing_parts.ts";
import { OpsHead } from "./Head.tsx";
import { Section } from "./Section.tsx";
import { Input } from "../Input.tsx";
import { Select } from "../Select.tsx";

export function PeeringPane({ state }: { state: PeeringState | null }) {
	const held = useRoomsState(useShallow((page) => ({
		convs: page.convs,
		target: page.opsDirs.peering ?? null,
		home: page.homeDirectory,
		dirs: page.dirs,
	})));
	const sources = peeringSourcesOf(held.convs, held.target, held.home, held.dirs);
	const session = useRoomsSession();
	const [picked, setPicked] = useState("");
	/** The published name, once the reader has touched it. An untouched field
	 * follows the picked room's own name. */
	const [named, setNamed] = useState<string | null>(null);
	const [published, setPublished] = useState("");
	/** The name last asked for, which a refusal said later is about. */
	const asked = useRef("");
	const { save: publish, settling } = useFormSave(
		async (chosen: PeeringSource, as: string) => {
			if (as === "") {
				document.getElementById("peeringName")?.focus();
				return fieldRequired;
			}
			asked.current = as;
			setPublished("");
			const why = await session.publishPeeredRoom(chosen.key, as);
			if (why === "") {
				setPublished(as);
				setNamed(null);
			}
			return why;
		},
		(why) => publishRefused(asked.current, why),
		state !== null,
	);

	// A room the reader picked or named stays the one published. If its directory
	// goes, they pick again rather than publish another room under that name.
	const source = picked === "" ? sources[0] ?? null : sources.find((row) => row.key === picked) ?? null;
	useChangeGroup(null, {
		dirty: state !== null && named !== null && named !== source?.room,
		discard: () => {
			setNamed(null);
			publish.clear();
		},
		settling,
	});

	if (state === null) return null;

	const name = named ?? source?.room ?? "";

	return (
		<div className="ops-pane" ref={standingParts}>
			<OpsHead cap="peering">{peeringLead}</OpsHead>
			<Section title={peeringPublishTitle}>
				{sources.length === 0 ? <p className="empty">{peeringNothingToPublish}</p> : (
					<form
						className="group"
						onSubmit={(event) => {
							event.preventDefault();
							// The submitted controls are authoritative. Reading the
							// rendered-state closure here can lag a very fast type-and-submit
							// sequence by one React commit and publish the previous name.
							const submitted = new FormData(event.currentTarget);
							const sourceKey = String(submitted.get("source") ?? "");
							const chosen = sources.find((row) => row.key === sourceKey) ?? null;
							const as = String(submitted.get("name") ?? "");
							if (chosen !== null) void publish.run(chosen, as);
						}}
					>
						<Field id="peeringSource" label={opsPeeringRoomLabel}>
							{(wiring) => (
								<Select
									id={wiring.id}
									name="source"
									value={source?.key ?? ""}
									disabled={publish.busy}
									onChange={(event) => {
										setPicked(event.target.value);
										setNamed(null);
										setPublished("");
										publish.clear();
									}}
								>
									{source === null && <option value="" disabled>{peeringPickRoom}</option>}
									{sources.map((row) => (
										<option key={row.key} value={row.key}>
											{peeringSourceOption(row.room, row.directory)}
										</option>
									))}
								</Select>
							)}
						</Field>
						<Field
							id="peeringName"
							label={opsPeeringAsLabel}
							hint={peeringAsHint}
							said={publish.why}
						>
							{(wiring) => (
								<Input
									id={wiring.id}
									name="name"
									type="text"
									enterKeyHint="go"
									value={name}
									busy={publish.busy}
									onChange={(event) => {
										setNamed(event.target.value);
										if (source !== null) setPicked(source.key);
										setPublished("");
										publish.clear();
									}}
									{...identifierField}
									placeholder={peeringAsPlaceholder}
									aria-describedby={wiring.describedBy}
									aria-invalid={wiring.invalid}
								/>
							)}
						</Field>
						<div className="actions">
							<Button
								id="peeringPublish"
								type="submit"
								busy={publish.busy}
								disabled={source === null}
							>
								{publish.busy ? peeringPublishingAction : peeringPublish}
							</Button>
						</div>
						{/* It stands while the list below shows the room live under that name. */}
						{state.publications.some((row) => row.name === published && row.phase === "live") && (
							<Said kind="success">{peeringListedAs(published)}</Said>
						)}
					</form>
				)}
			</Section>
			<Section title={peeringPublishedTitle} count={state.publications.length}>
				{state.publications.length === 0
					? <p className="empty">{peeringPublishedEmpty}</p>
					: (
						<ul className="entries" id="peeringList">
							{state.publications.map((row) => <Publication key={row.id} row={row} />)}
						</ul>
					)}
			</Section>
		</div>
	);
}

/** One room this tab lists here, with the act that takes the listing back. */
function Publication({ row }: { row: PeeringState["publications"][number] }) {
	const session = useRoomsSession();
	const { asking, ask, act: revoke, question } = useAskedAction(
		() => session.revokePeeredPublication(row.id),
		(why) => revokeRefused(row.name, why),
	);
	// Nobody came in through a listing that failed, so its Revoke asks nothing.
	const failed = row.phase === "failed";
	return (
		<li className="entry" data-phase={row.phase}>
			<div className="entry-head">
				<span className="entry-name">{row.name}</span>
				{
					/* The row's own word on what is in flight. A busy Revoke while the
					   publish is still landing would announce the wrong act, so
					   publishing shows as a quiet word and the control arrives with the
					   authority it names. */
				}
				{row.phase === "publishing"
					? <span className="entry-meta">{peeringPublishing}</span>
					: (
						<div className="actions">
							{!asking && (
								<Button
									id={`peeringRevokeAsk-${row.id}`}
									type="button"
									variant="quiet"
									busy={revoke.busy}
									aria-label={peeringRevokeLabel(row.name)}
									onClick={() => failed ? void revoke.run() : ask(true)}
								>
									{failed ? peeringRevoke : peeringRevokeAsk}
								</Button>
							)}
						</div>
					)}
			</div>
			<p className="entry-meta">{peeringFrom(row.source)}</p>
			{failed && <Said kind="failure">{peeringFailed}</Said>}
			{asking && row.phase !== "publishing" && (
				<Confirm
					label={peeringRevokeLabel(row.name)}
					say={peeringRevokeSay}
					keep={peeringRevokeKeep}
					commit={peeringRevoke}
					commitId={`peeringRevoke-${row.id}`}
					{...question}
				/>
			)}
			{revoke.why !== "" && <Said id={`peeringRowWhy-${row.id}`} kind="failure">{revoke.why}</Said>}
		</li>
	);
}
