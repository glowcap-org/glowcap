// A card's presses on the access it is about. The card shows the last refused
// one by the rule `pressRefused` keeps, and one refused after the card has gone
// is said in a notice that names the access.
import { useCallback, useState } from "react";
import { accessChangeRefused } from "../../../lib/text/controls.ts";
import { managedAccessText as text } from "../../../lib/text/managed_access.ts";
import { useSayLate } from "../late_refusal.ts";
import { pressRefused } from "../session/managed/access_card.ts";
import type { HeldControl } from "../session/managed/held_control.ts";
import { controlName } from "./control_facts.ts";
import type { PressRefusal } from "../session/managed/press_answer.ts";
import { useManagedSession } from "../session/managed/context.tsx";

/** Says how a change to `control` was refused, once its surface has gone or
 * while `shown` is false. */
export function useAccessLate(shown = true): (control: HeldControl, why: string) => void {
	const sayLate = useSayLate(shown);
	return (control, why) => sayLate(why, (said) => accessChangeRefused(controlName(control, text), said));
}

/** `press` settles to whether the owner took it. A fault the owner reported
 * rejects, and the caller ends its run. */
export function useAccessPress(control: HeldControl, shown = true): {
	readonly said: string | null;
	readonly press: (gesture: () => Promise<unknown>) => Promise<boolean>;
	readonly clear: () => void;
} {
	const { management } = useManagedSession();
	const sayLate = useAccessLate(shown);
	const [refusal, setRefusal] = useState<PressRefusal | null>(null);
	const clear = useCallback(() => setRefusal(null), []);
	return {
		said: pressRefused(refusal, management, control),
		clear,
		press: async (gesture) => {
			clear();
			const refused = await management.answer(control, gesture);
			setRefusal(refused);
			sayLate(control, refused?.said ?? "");
			return refused == null;
		},
	};
}
