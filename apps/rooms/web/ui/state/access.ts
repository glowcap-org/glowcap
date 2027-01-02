// How this page may use its session: whether its access stands, and what it
// permits.

import type { RoomsPermission } from "../../../lib/generated/session_content_data.ts";

export interface UseView {
	status: "active" | "paused" | "revoked" | "outOfScope";
	effective?: { permissions: RoomsPermission[] };
}

/** Whether `access` is active and carries `permission`. The page and its
 * session both ask here, so a control never offers what the session refuses. */
export function permitted(access: UseView, permission: RoomsPermission): boolean {
	return access.status === "active" && access.effective?.permissions.includes(permission) === true;
}

/** Only the status and the effective permissions belong in page state.
 * A new session confirmation can describe the same access. */
export function displayAccess(previous: UseView, source: UseView): UseView {
	const prior = previous.effective?.permissions;
	const permissions = source.status === "active" ? source.effective?.permissions : undefined;
	if (
		previous.status === source.status && (prior === permissions ||
			(prior != null && permissions != null && prior.length === permissions.length &&
				prior.every((permission, i) => permission === permissions[i])))
	) return previous;
	return permissions == null
		? { status: source.status }
		: { status: source.status, effective: { permissions: [...permissions] } };
}
