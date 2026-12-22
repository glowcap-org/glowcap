import type { MouseEvent } from "react";

/** Whether following this link stays in this tab. */
export function landsHere(press: MouseEvent<HTMLElement>): boolean {
	if (press.defaultPrevented || press.button !== 0) return false;
	return !press.metaKey && !press.ctrlKey && !press.shiftKey && !press.altKey;
}
