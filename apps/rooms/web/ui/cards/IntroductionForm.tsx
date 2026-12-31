// The form that writes how its reader is introduced in one room. It loads when
// the reader asks to edit.

import { useEffect, useRef, useState } from "react";
import { MAX_PROFILE_ABOUT } from "../../../lib/limits.ts";
import {
	type MemberProfile,
	MemberProfileSchema,
	type ProfileKind,
	ProfileKindSchema,
} from "../../../lib/room/presence.ts";
import { profileRefused } from "../../../lib/text/controls.ts";
import { memberProfileLabels } from "../../../lib/text/conversation.ts";
import { memberProfileText } from "../../../lib/text/member_card.ts";
import { Button } from "../controls/Button.tsx";
import { useChangeGroup } from "../behavior/commitment.tsx";
import { Field } from "../controls/Field.tsx";
import { useFormSave } from "../behavior/form_save.ts";
import { Input } from "../controls/Input.tsx";
import { Said } from "../controls/Said.tsx";
import { Select } from "../controls/Select.tsx";
import { INTRODUCTION_GROUP } from "../settings/change_groups.ts";

export function IntroductionForm({ room, profile, onWriting, onSave, onDone }: {
	room: string;
	profile: MemberProfile | undefined;
	/** Hears whether the form holds words not yet saved. */
	onWriting: (writing: boolean) => void;
	onSave: (kind: ProfileKind, about: string) => Promise<void>;
	onDone: () => void;
}) {
	const kindSelect = useRef<HTMLSelectElement>(null);
	// The profile can change elsewhere under an open form, which is no edit here.
	const [opened] = useState<{ kind: ProfileKind; about: string }>({
		kind: profile?.kind ?? "",
		about: profile?.about ?? "",
	});
	const [kind, setKind] = useState(opened.kind);
	const [about, setAbout] = useState(opened.about);
	const [refusedAbout, setRefusedAbout] = useState("");
	const { save, settling } = useFormSave(async () => {
		await onSave(kind, about);
		onDone();
	}, (why) => profileRefused(room, why));
	const writing = kind !== opened.kind || about !== opened.about;
	useChangeGroup(INTRODUCTION_GROUP, { dirty: writing, discard: onDone, settling });
	useEffect(() => {
		onWriting(writing);
		return () => onWriting(false);
	}, [onWriting, writing]);
	useEffect(() => kindSelect.current?.focus(), []);
	function submit() {
		if (!MemberProfileSchema.safeParse({ kind, about }).success) {
			setRefusedAbout(memberProfileText.singleLine);
			return;
		}
		void save.run();
	}
	return (
		<form
			className="member-profile-form"
			onSubmit={(event) => {
				event.preventDefault();
				submit();
			}}
		>
			<fieldset>
				<legend>{memberProfileText.title(room)}</legend>
				<p className="hint guidance">{memberProfileText.scope}</p>
				<Field id="roomProfileKind" label={memberProfileText.type}>
					{({ id }) => (
						<Select
							id={id}
							ref={kindSelect}
							value={kind}
							disabled={save.busy}
							onChange={(event) => {
								setKind(ProfileKindSchema.parse(event.currentTarget.value));
								save.clear();
							}}
						>
							<option value="">{memberProfileText.undeclared}</option>
							{(["person", "bot", "assisted"] as const).map((value) => (
								<option key={value} value={value}>{memberProfileLabels[value]}</option>
							))}
						</Select>
					)}
				</Field>
				<Field id="roomProfileAbout" label={memberProfileText.introduction} said={refusedAbout}>
					{({ id, describedBy, invalid }) => (
						<Input
							id={id}
							value={about}
							maxLength={MAX_PROFILE_ABOUT}
							busy={save.busy}
							aria-describedby={describedBy}
							aria-invalid={invalid}
							onChange={(event) => {
								setAbout(event.currentTarget.value);
								setRefusedAbout("");
								save.clear();
							}}
						/>
					)}
				</Field>
				{save.why !== "" && <Said kind="failure">{save.why}</Said>}
				<div className="actions">
					<Button variant="quiet" disabled={save.busy} onClick={onDone} type="button">
						{memberProfileText.cancel}
					</Button>
					<Button variant="primary" type="submit" busy={save.busy} busyLabel={memberProfileText.saving}>
						{memberProfileText.save}
					</Button>
				</div>
			</fieldset>
		</form>
	);
}
