// The published session permission groups, and what each command asks for,
// held to the powers that must stay apart.

import { SESSION_COMMAND_REQUIREMENTS, SESSION_CONTENT } from "../../lib/generated/session_content_data.ts";
import { fail } from "../support/fail.ts";

Deno.test("session content metadata keeps workspace, custody and target powers separate", () => {
	const { participation, custody } = SESSION_CONTENT.groups;
	const fields = new Set<string>([...participation, ...custody]);
	if (fields.size !== participation.length + custody.length) fail("preset groups overlap");
	if (
		SESSION_CONTENT.presets.administrator.values.some((permission: string) =>
			participation.some((field: string) => field === permission)
		)
	) {
		fail("custody preset acquired participation");
	}
	if (SESSION_COMMAND_REQUIREMENTS.linkRoom !== null) fail("plan builder became a callable command");
	for (const name of ["selectArchive", "dropRoomManager", "dropRoomModerator"] as const) {
		if (!SESSION_COMMAND_REQUIREMENTS[name].workspace.some((permission) => permission === "manageCustody")) {
			fail(`${name} lost custody requirement`);
		}
	}
	for (const name of ["leaveDirectory", "leaveConversation", "closeDirect"] as const) {
		if (SESSION_COMMAND_REQUIREMENTS[name].targets.length) fail(`${name} cannot release unavailable custody`);
	}
});
