import type { RoomsPermission } from "../../../../lib/session_content_data.ts";
import type { UseView } from "./model.ts";

/** Whether `access` is active and carries `permission`. The page and its
 * session both ask here, so a control never offers what the session refuses. */
export function permitted(access: UseView, permission: RoomsPermission): boolean {
	return access.status === "active" && access.effective?.permissions.includes(permission) === true;
}
