// Which direct conversation reaches a member, as the Rust application rules it.

import * as z from "zod/mini";
import { applicationModule, applicationProjection } from "../../rust/application.ts";
import type { WorkspaceIntent } from "../model.ts";

/** Which direct row reaches a member, by the rule the session holds: the open
 * row a new route is given back to, and the closed row a new route reopens
 * when none is open. Each is a conversation id, or null. */
interface DirectReach {
	readonly open: string | null;
	readonly reopened: string | null;
}

const DirectReachSchema = z.object({
	open: z.nullable(z.number()),
	reopened: z.nullable(z.number()),
});

export function directReach(intent: WorkspaceIntent, directory: string, registration: string): DirectReach {
	const rows = intent.conversations.map((row) =>
		row.kind === "direct"
			? { directory: row.directory, registration: row.introduction?.registration ?? null, closed: row.closed }
			: null
	);
	const encoded = applicationModule().directReach(JSON.stringify(rows), directory, registration);
	const reach = applicationProjection(encoded, DirectReachSchema, "direct reach");
	const id = (at: number | null) => at == null ? null : intent.conversations[at]?.id ?? null;
	return { open: id(reach.open), reopened: id(reach.reopened) };
}
