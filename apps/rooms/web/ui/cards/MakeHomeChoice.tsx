// The join card's offer, while connecting a directory to a session whose home
// directory is missing or disconnected, to make that directory home.

import { useState } from "react";
import { Checkbox } from "../controls/Checkbox.tsx";
import { joinMakeHome } from "../../../lib/text/join.ts";

/** The form field that carries the choice. */
export const MAKE_HOME_FIELD = "makeHome";

/** Checked by default for a session's first directory, the one a blank address
 * should mean, and for this server's own when home is disconnected. Another
 * directory takes home only when somebody asks. */
export function MakeHomeChoice({ byDefault }: { byDefault: boolean }) {
	// The browser resets the form once its connect settles, to each field's
	// default. The default is the reader's choice, so a refusal keeps it.
	const [chosen, setChosen] = useState(byDefault);
	return (
		<label className="check-row">
			<Checkbox
				id="makeHome"
				name={MAKE_HOME_FIELD}
				defaultChecked={chosen}
				onChange={(event) => setChosen(event.currentTarget.checked)}
			/>
			<span>{joinMakeHome}</span>
		</label>
	);
}
