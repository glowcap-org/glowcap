// Choosing the name one directory knows its reader by. An empty field takes the
// name it offers, as the join card's does.

import { useEffect, useRef, useState } from "react";
import { avatarLabel } from "../../../lib/text/controls.ts";
import { joinNickHint, joinNickLabel, nameAskStop } from "../../../lib/text/join.ts";
import { useAsyncAction } from "../async_action.ts";
import { Avatar } from "../Avatar.tsx";
import { JoinField, JoinPrefix } from "../cards/JoinField.tsx";
import { useChangeGroup } from "../commitment.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { Field } from "../Field.tsx";
import { identifierField } from "../field.ts";
import { useRoomsState } from "../hooks.ts";
import { JOIN_DEFAULT_NICK } from "../joining.ts";
import { MAX_NICK, nickRefusal } from "../limits.ts";
import { NAME_ASK_GROUP } from "../settings/change_groups.ts";
import type { NameAsk } from "../store/projection.ts";
import { WorkingAction } from "../WorkingAction.tsx";

export function NameForm({ ask }: { ask: NameAsk }) {
	const session = useRoomsSession();
	const requested = useRoomsState((state) => state.dirs.get(ask.directory)?.requestedNick ?? "");
	// A name the directory refused is there to be changed.
	const [first] = useState(ask.why === "" ? "" : requested);
	const [nick, setNick] = useState(first);
	const [refused, setRefused] = useState(ask.why);
	const offered = requested === "" ? JOIN_DEFAULT_NICK : requested;
	const field = useRef<HTMLInputElement>(null);
	useEffect(() => field.current?.focus(), []);
	const take = useAsyncAction(async (signal) => {
		setRefused("");
		const why = (nick === "" ? null : nickRefusal(nick)) ??
			await session.takeName(
				ask.directory,
				nick === "" ? { kind: "automatic", base: offered } : { kind: "exact", name: nick },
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
							<Avatar name={nick || offered} />
						</JoinPrefix>
						<input
							ref={field}
							id={wiring.id}
							placeholder={offered}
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
