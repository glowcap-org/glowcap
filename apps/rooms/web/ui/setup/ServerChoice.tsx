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
	serverTest,
	serverTestAnswers,
	serverTestAnswersKept,
	settingsServerExample,
	settingsServerHint,
} from "../../../lib/text/server_choice.ts";
import { serverAddressName, settingsServerRefused } from "../../../lib/text/settings.ts";
import { reloadNow } from "../browser/opening_screen.ts";
import { Button } from "../controls/Button.tsx";
import { Field } from "../controls/Field.tsx";
import { addressField } from "../behavior/field.ts";
import { Input } from "../controls/Input.tsx";
import { chooseServer, chosenServer, ownServer, serverBase } from "../server/server_choice.ts";
import { probeOutcome, type Tested, testShown } from "../server/server_probe.ts";
import { Said } from "../controls/Said.tsx";
import { refusalText } from "../../../lib/text/failure.ts";
import { useChangeGroup } from "../behavior/commitment.tsx";
import { SERVER_ADDRESS_GROUP } from "../behavior/change_groups.ts";
import { ServerTrouble, troubleSaid } from "./ServerTrouble.tsx";

// The dialog's other act travels with its form, so opening Settings fetches neither.
export { ServerRemoval } from "./ServerRemoval.tsx";

const saveNow: RequestServerSave = (save) => save();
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
		requestSave = saveNow,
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
	const [own] = useState(ownServer);
	const read = serverBase(typed);
	// The page's own server is what no choice means, typed or left blank.
	const changed = "base" in read ? (read.base === own ? null : read.base) !== saved : true;
	useChangeGroup(group, {
		dirty: changed,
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
	const [tested, setTested] = useState<Tested | null>(null);
	// The address under test. Typing another frees the button to test that one.
	const [testing, setTesting] = useState<string | null>(null);
	const latest = useRef(0);
	// What a blank address tests is the server this page came from.
	const testBase = "base" in read ? read.base ?? own : null;
	const test = async () => {
		if (testBase == null) {
			setWhy(settingsServerRefused);
			return;
		}
		const run = ++latest.current;
		setTesting(testBase);
		setTested(null);
		setWhy("");
		const outcome = await probeOutcome(testBase);
		if (run !== latest.current) return;
		setTested({ base: testBase, outcome });
		setTesting(null);
	};
	// A result belongs to the address it tested, so typing past it clears it.
	const shown = testShown(tested, testBase);
	const result = shown.said;
	// Only a server that answered is kept. Going without one is Remove's to ask.
	const proven = result?.kind === "answers";
	const busy = testing != null && testing === testBase;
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
					if (!busy) void test();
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
					hint={settingsServerHint(own != null)}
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
							placeholder={own ?? settingsServerExample}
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
					busy={busy}
					// Off only when there is nothing to test: a blank field on a page
					// with no server. A refused address is tested so the test can say why.
					disabled={"base" in read && testBase == null}
					onClick={() => void test()}
				>
					{serverTest}
				</Button>
			</div>
			{result?.kind === "answers"
				? <Said id="serverTestSaid" kind="success">{changed ? serverTestAnswers : serverTestAnswersKept}</Said>
				: result != null && testBase != null &&
					<ServerTrouble id="serverTestSaid" base={testBase} trouble={troubleSaid(result)} />}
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
