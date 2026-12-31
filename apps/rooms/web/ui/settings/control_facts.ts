// What a settings card says of a held control: its name, its permissions, and
// where the links it publishes lead.
import type { RoomsPermission } from "../../../lib/session_content_data.ts";
import { managedAccessText as text } from "../../../lib/text/managed_access.ts";
import { described, type HeldControl, knownLabel, OWN_CONTROL } from "../session/managed/access/held_control.ts";

/** Whether links this control publishes lead to this browser, which people
 * reach through its Rooms server. Only the browser's own control manages a
 * session this browser runs. Every other control publishes at the session it
 * manages, reached as it already is. */
export const publishesHere = (control: HeldControl): boolean => control.id === OWN_CONTROL;
/** What a held control is called: its access's label, or what it is. */
export function controlName(control: HeldControl): string {
	const known = knownLabel(control);
	if (known !== "") return known;
	if (control.id === OWN_CONTROL) return text.ownControl;
	return !described(control) || control.state.powers.available ? text.held : text.revokedName;
}
/** The permissions this viewer knows the control's access to have. */
export function knownPermissions(control: HeldControl): readonly RoomsPermission[] {
	return (described(control) ? control.state.grant?.configured.permissions : null) ??
		control.committed?.permissions ??
		[];
}
