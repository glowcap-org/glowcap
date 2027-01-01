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
