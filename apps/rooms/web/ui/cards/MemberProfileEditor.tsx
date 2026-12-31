// The way into the reader's introduction in one room, and its form once asked
// for. Focus comes back to the button when the form goes.

import { Suspense, useEffect, useRef, useState } from "react";
import type { MemberProfile, ProfileKind } from "../../../lib/room/presence.ts";
import { memberProfileText } from "../../../lib/text/member_card.ts";
import { Button } from "../controls/Button.tsx";
import { arriving, kept } from "../behavior/lazy.ts";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { LoadingSurface } from "../controls/Loading.tsx";

/** The form that writes an introduction, once its reader asks to edit it. */
const loadIntroductionForm = kept(() => import("./IntroductionForm.tsx"));

const IntroductionForm = arriving(loadIntroductionForm, (module) => module.IntroductionForm);

export function MemberProfileEditor({ room, profile, onWriting, onSave }: {
	room: string;
	profile: MemberProfile | undefined;
	/** Hears whether the form holds words not yet saved. */
	onWriting: (writing: boolean) => void;
	onSave: (kind: ProfileKind, about: string) => Promise<void>;
}) {
	const editButton = useRef<HTMLButtonElement>(null);
	const restoreFocus = useRef(false);
	const [editing, setEditing] = useState(false);
	useEffect(() => {
		if (!editing && restoreFocus.current) editButton.current?.focus();
	}, [editing]);
	if (editing) {
		return (
			<ErrorBoundary part={memberProfileText.title(room)}>
				<Suspense fallback={<LoadingSurface what={memberProfileText.title(room)} layout="pane" now />}>
					<IntroductionForm
						room={room}
						profile={profile}
						onWriting={onWriting}
						onSave={onSave}
						onDone={() => setEditing(false)}
					/>
				</Suspense>
			</ErrorBoundary>
		);
	}
	return (
		<Button
			variant="quiet"
			ref={editButton}
			onClick={() => {
				restoreFocus.current = true;
				setEditing(true);
			}}
		>
			{profile ? memberProfileText.edit : memberProfileText.add}
		</Button>
	);
}
