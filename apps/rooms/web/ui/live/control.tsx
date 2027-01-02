// A control of a live object as a view presses it. A view draws a control
// only when its copy names it and the view may call one, so there is nothing
// to press otherwise. A press settles once: a second press while it is out
// is the same press, and a refused one says why under what it belongs to.
import { type ActionView, useAsyncAction } from "../behavior/async_action.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { Said } from "../controls/Said.tsx";
import type { LiveCall } from "./kind.ts";

/** One control's press. Its run takes what the verb takes. */
export type ControlPress = ActionView<[body: string]>;

/** The press of `control` with `verb`, or null when there is nothing to
 * press: the copy names no such control, or this view calls none. `late` words
 * a refusal that lands once the view has closed. Without it the press ends
 * with its view. `shown` is false while the view draws the refusal nowhere. */
export function useControl(
	call: LiveCall | null,
	control: { readonly reference: number } | null,
	verb: string,
	late?: (why: string) => string,
	shown = true,
): ControlPress | null {
	const say = useLateRefusal(late ?? String);
	const press = useAsyncAction(
		async (_signal: AbortSignal, body: string) => {
			if (call != null && control != null) await call(control.reference, verb, body);
		},
		late == null ? undefined : say,
		shown,
	);
	return call == null || control == null ? null : press;
}

/** Why the last press of a control did nothing, while the control is still there to press. */
export function ControlRefused({ press }: { press: ControlPress | null }) {
	if (press == null || press.why === "") return null;
	return <Said kind="failure" className="live-refused">{press.why}</Said>;
}
