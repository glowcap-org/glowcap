// A control of a live object as a view presses it. A view draws a control
// only when its copy names it and the view may call one, so there is nothing
// to press otherwise. A press settles once: a second press while it is out
// is the same press, and a refused one says why under what it belongs to.
import { type ActionRun, useAsyncAction } from "../async_action.ts";
import { Said } from "../Said.tsx";
import type { LiveCall } from "./kind.ts";

/** One control's press. Its run takes what the verb takes. */
export type ControlPress = ActionRun<[body: string]>;

/** The press of `control` with `verb`, or null when there is nothing to
 * press: the copy names no such control, or this view calls none. */
export function useControl(
	call: LiveCall | null,
	control: { readonly reference: number } | null,
	verb: string,
): ControlPress | null {
	const press = useAsyncAction((_signal: AbortSignal, body: string) =>
		call == null || control == null ? Promise.resolve() : call(control.reference, verb, body)
	);
	return call == null || control == null ? null : press;
}

/** Why the last press of a control did nothing, while the control is still there to press. */
export function ControlRefused({ press }: { press: ControlPress | null }) {
	if (press == null || press.why === "") return null;
	return <Said kind="failure" className="live-refused">{press.why}</Said>;
}
