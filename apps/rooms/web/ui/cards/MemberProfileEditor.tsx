import { useEffect, useRef, useState } from "react";
import { MAX_PROFILE_ABOUT } from "../../../lib/limits.ts";
import {
	type MemberProfile,
	MemberProfileSchema,
	type ProfileKind,
	ProfileKindSchema,
} from "../../../lib/room/presence.ts";
import { memberProfileLabels, memberProfileText } from "../../../lib/text/conversation.ts";
import { Field } from "../Field.tsx";
import { Input } from "../Input.tsx";
import { Select } from "../Select.tsx";
import { Said } from "../Said.tsx";
import { Button } from "../Button.tsx";
import { useChangeGroup } from "../commitment.tsx";
import { useFormSave } from "../form_save.ts";
import { profileRefused } from "../../../lib/text/controls.ts";

/** What the card holding the form asks about before it closes. */
export const INTRODUCTION_GROUP = "introduction";

export function MemberProfileEditor({ room, profile, onWriting, onSave }: {
	room: string;
	profile: MemberProfile | undefined;
	/** Hears whether the form holds words not yet saved. */
	onWriting: (writing: boolean) => void;
	onSave: (kind: ProfileKind, about: string) => Promise<void>;
}) {
	const editButton = useRef<HTMLButtonElement>(null);
	const kindSelect = useRef<HTMLSelectElement>(null);
	const restoreFocus = useRef(false);
	const [editing, setEditing] = useState(false);
	const [kind, setKind] = useState<ProfileKind>("");
	const [about, setAbout] = useState("");
	// The profile can change elsewhere under an open form, which is no edit here.
	const [opened, setOpened] = useState({ kind, about });
	const [refusedAbout, setRefusedAbout] = useState("");
	const { save, settling } = useFormSave(async () => {
		await onSave(kind, about);
		setEditing(false);
	}, (why) => profileRefused(room, why));
	const writing = editing && (kind !== opened.kind || about !== opened.about);
	useChangeGroup(INTRODUCTION_GROUP, {
		onConversation: true,
		dirty: writing,
		discard: () => setEditing(false),
		settling,
	});
	useEffect(() => onWriting(writing), [onWriting, writing]);
	useEffect(() => {
		if (editing) kindSelect.current?.focus();
		else if (restoreFocus.current) editButton.current?.focus();
	}, [editing]);
	if (!editing) {
		return (
			<Button
				variant="quiet"
				ref={editButton}
				onClick={() => {
					const { kind = "", about = "" } = profile ?? {};
					setKind(kind);
					setAbout(about);
					setOpened({ kind, about });
					save.clear();
					setRefusedAbout("");
					restoreFocus.current = true;
					setEditing(true);
				}}
			>
				{profile ? memberProfileText.edit : memberProfileText.add}
			</Button>
		);
	}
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
					<Button variant="quiet" disabled={save.busy} onClick={() => setEditing(false)} type="button">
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
