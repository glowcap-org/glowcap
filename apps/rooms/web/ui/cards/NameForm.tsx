// Choosing the name one directory knows its reader by. An empty field asks again
// for the name they had, when there was one.

import { useEffect, useRef, useState } from "react";
import { avatarLabel } from "../../../lib/text/controls.ts";
import { joinNickHint, joinNickLabel, nameAskNeeded, nameAskStop } from "../../../lib/text/join.ts";
import { useAsyncAction } from "../behavior/async_action.ts";
import { Avatar } from "../controls/Avatar.tsx";
import { JoinField, JoinPrefix } from "./JoinField.tsx";
import { useChangeGroup } from "../behavior/commitment.tsx";
import { useSessionActs } from "../session/acts.ts";
import { Field } from "../controls/Field.tsx";
import { identifierField } from "../behavior/field.ts";
import { useRoomsState } from "../state/use_state.ts";
import { MAX_NICK } from "../../../lib/generated/application_data.ts";
import { nickRefusal } from "../rust/application.ts";
import { NAME_ASK_GROUP } from "../behavior/change_groups.ts";
import type { NameAsk } from "../state/store.ts";
import { WorkingAction } from "../controls/WorkingAction.tsx";

export function NameForm({ ask }: { ask: NameAsk }) {
	const acts = useSessionActs();
	const requested = useRoomsState((state) => state.dirs.get(ask.directory)?.requestedNick ?? "");
	// A name the directory refused is there to be changed.
	const [first] = useState(ask.why === "" ? "" : requested);
	const [nick, setNick] = useState(first);
	const [refused, setRefused] = useState(ask.why);
	const field = useRef<HTMLInputElement>(null);
	useEffect(() => field.current?.focus(), []);
	const take = useAsyncAction(async (signal) => {
		setRefused("");
		if (nick === "" && requested === "") return nameAskNeeded;
		const why = (nick === "" ? null : nickRefusal(nick)) ??
			await acts.takeName(
				ask.directory,
				nick === "" ? { kind: "automatic", base: requested } : { kind: "exact", name: nick },
				signal,
			);
		if (why === "" && !signal.aborted) ask.named();
		return why;
	});
	const change = (next: string) => {
		setNick(next);
		setRefused("");
		take.clear();
	};
	useChangeGroup(NAME_ASK_GROUP, { dirty: nick !== first && !take.busy, discard: () => change(first) });
	return (
		<form
			className="group"
			onSubmit={(event) => {
				event.preventDefault();
				void take.run();
			}}
		>
			<Field id="nameAskNick" label={joinNickLabel} hint={joinNickHint} said={take.why || refused || undefined}>
				{(wiring) => (
					<JoinField invalid={wiring.invalid}>
						<JoinPrefix label={avatarLabel}>
							<Avatar name={nick || requested} />
						</JoinPrefix>
						<input
							ref={field}
							id={wiring.id}
							placeholder={requested}
							enterKeyHint="go"
							{...identifierField}
							autoComplete="nickname"
							aria-describedby={wiring.describedBy}
							aria-invalid={wiring.invalid}
							maxLength={MAX_NICK}
							readOnly={take.busy}
							value={nick}
							onChange={(event) => change(event.currentTarget.value)}
						/>
					</JoinField>
				)}
			</Field>
			<WorkingAction
				type="submit"
				id="nameAskTake"
				size="large"
				block
				busy={take.busy}
				stopId="nameAskStop"
				stopLabel={nameAskStop}
				onStop={take.cancel}
			>
				{ask.act}
			</WorkingAction>
		</form>
	);
}
