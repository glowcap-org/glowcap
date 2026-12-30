// The Rooms server this browser uses, chosen in Settings, under Connection, and on
// session setup. The choice belongs to the device, so it is open whatever the
// session allows. A session keeps the server it opened with, so saving under an
// open session reloads the page, and the caller says what saving leads to.
// Test asks the typed server the question the session will ask, and only a
// change that answered can be saved, so a server that turns this page away is
// found before it is kept, not after.

import { useEffect, useRef, useState } from "react";
import { saveAndReload } from "../../../lib/text/controls.ts";
import {
	serverAddressName,
	serverReplyTimedOut,
	serverReplyUnavailable,
	serverTest,
	serverTestAnswers,
	serverTestBlocked,
	serverTestElsewhere,
	settingsServerExample,
	settingsServerHint,
	settingsServerRefused,
} from "../../../lib/text/settings.ts";
import { reloadNow } from "../boot.ts";
import { Button } from "../Button.tsx";
import { Field } from "../Field.tsx";
import { addressField } from "../field.ts";
import { Input } from "../Input.tsx";
import { chooseServer, chosenServer, serverBase } from "../server_choice.ts";
import { probeOutcome, type Tested, testShown } from "../server_probe.ts";
import { Said } from "../Said.tsx";
import { refusalText } from "../../../lib/text/failure.ts";
import { pageBase, servedByRooms } from "../page_base.ts";
import { useChangeGroup } from "../commitment.tsx";
import { SERVER_ADDRESS_GROUP } from "./change_groups.ts";
import { ServerSignIn } from "./ServerSignIn.tsx";

export type RequestServerSave = (save: () => void) => void;

/** `framed` is the dialog's own well around the form, and focus on the field
 * the reader opened it for. In a card the card is the well already. `onSaved`
 * runs once the choice is kept, by default the covered reload every server
 * change takes, and `saveLabel` says what it leads to. */
export function ServerChoice(
	{
		group = SERVER_ADDRESS_GROUP,
		onSaved = reloadNow,
		saveLabel = saveAndReload,
		framed = false,
		requestSave = (save) => save(),
	}: {
		/** What this draft registers as, apart from another open beside it. */
		group?: string;
		onSaved?: () => void;
		requestSave?: RequestServerSave;
		saveLabel?: string;
		framed?: boolean;
	},
) {
	const [saved] = useState(chosenServer);
	const [typed, setTyped] = useState(saved ?? "");
	useChangeGroup(group, {
		dirty: typed !== (saved ?? ""),
		discard: () => {
			setTyped(saved ?? "");
			setWhy("");
		},
	});
	const field = useRef<HTMLInputElement>(null);
	useEffect(() => {
		if (framed) field.current?.focus();
	}, [framed]);
	const [why, setWhy] = useState("");
	const [served] = useState(servedByRooms);
	const [tested, setTested] = useState<Tested | null>(null);
	const [testing, setTesting] = useState(false);
	const read = serverBase(typed);
	const changed = "base" in read ? read.base !== saved : true;
	// What a blank address tests is the server this page came from.
	const testBase = "base" in read ? read.base ?? (served ? pageBase().href : null) : null;
	const test = async () => {
		if (testBase == null) {
			setWhy(settingsServerRefused);
			return;
		}
		setTesting(true);
		setWhy("");
		const outcome = await probeOutcome(testBase);
		setTested({ base: testBase, outcome });
		setTesting(false);
	};
	// A result belongs to the address it tested, so typing past it clears it.
	const shown = testShown(tested, testBase);
	const result = shown.said;
	// Only a server that answered is kept.
	// Choosing none, on a page with no server of its own, has nothing to ask.
	const proven = testBase == null || result?.kind === "answers";
	const savable = "base" in read && changed && proven;
	return (
		<form
			id="serverForm"
			className={framed ? "group well server-form" : "server-form"}
			onSubmit={(event) => {
				event.preventDefault();
				if (!("base" in read)) {
					setWhy(settingsServerRefused);
					return;
				}
				// Enter walks the same path the buttons show: test, then save.
				if (!proven) {
					if (!testing) void test();
					return;
				}
				if (!changed) return;
				requestSave(() => {
					const refused = chooseServer(read.base);
					if (refused != null) {
						setWhy(refusalText(refused));
						return;
					}
					onSaved();
				});
			}}
		>
			<div className="field-row">
				<Field
					id="serverAddress"
					label={serverAddressName}
					hint={settingsServerHint(served)}
					said={why !== "" ? why : shown.why}
				>
					{(wiring) => (
						<Input
							ref={field}
							id={wiring.id}
							{...addressField}
							value={typed}
							aria-describedby={wiring.describedBy}
							aria-invalid={wiring.invalid}
							placeholder={served ? pageBase().href : settingsServerExample}
							onChange={(event) => {
								setTyped(event.currentTarget.value);
								setWhy("");
							}}
							// What is typed is judged when the field is left, not on each key.
							onBlur={() => {
								if (typed.trim() !== "" && !("base" in read)) setWhy(settingsServerRefused);
							}}
							// A browser drops Enter while the submit button is off, and
							// Save is off until a test passes, so Enter submits here and
							// the form tests first.
							onKeyDown={(event) => {
								if (event.key !== "Enter") return;
								event.preventDefault();
								event.currentTarget.form?.requestSubmit();
							}}
						/>
					)}
				</Field>
				<Button
					id="serverTest"
					size="large"
					// The next step leads: Test until the change has answered.
					variant={changed && !proven ? "primary" : "quiet"}
					busy={testing}
					// Off only when there is nothing to test: a blank field on a page
					// with no server. A refused address is tested so the test can say why.
					disabled={"base" in read && testBase == null}
					onClick={() => void test()}
				>
					{serverTest}
				</Button>
			</div>
			{result != null && (
				<Said id="serverTestSaid" kind={result.kind === "answers" ? "success" : "warning"}>
					{result.kind === "answers"
						? serverTestAnswers
						: result.kind === "elsewhere"
						? serverTestElsewhere
						: result.kind === "unavailable"
						? serverReplyUnavailable(location.origin)
						: result.kind === "blocked"
						? serverTestBlocked(result.permission)
						: serverReplyTimedOut}
				</Said>
			)}
			{result?.kind === "unavailable" && testBase != null && <ServerSignIn base={testBase} />}
			<div className="actions" data-fill>
				{/* One act leads at a time: Save takes the lead once there is a tested change to save. */}
				<Button
					id="serverSave"
					type="submit"
					size="large"
					variant={savable ? "primary" : "quiet"}
					disabled={!savable}
				>
					{saveLabel}
				</Button>
			</div>
		</form>
	);
}
