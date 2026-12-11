import { invariant } from "../../../lib/invariant.ts";
import { createContext, type ReactNode, useContext, useMemo, useSyncExternalStore } from "react";
import { useRoomsSession } from "../controller/session.ts";
import type { OperatorActivity } from "../session/operator_activity.ts";

type ActivityView = Pick<OperatorActivity, "beginSweep" | "endSweep"> & ReturnType<OperatorActivity["snapshot"]>;
const OperatorActivityContext = createContext<ActivityView | null>(null);

export function OperatorActivityProvider({ children }: { children: ReactNode }) {
	const { operatorActivity } = useRoomsSession();
	const status = useSyncExternalStore(
		operatorActivity.subscribe,
		operatorActivity.snapshot,
		operatorActivity.snapshot,
	);
	const value = useMemo(
		() => ({ ...status, beginSweep: operatorActivity.beginSweep, endSweep: operatorActivity.endSweep }),
		[status, operatorActivity],
	);
	return <OperatorActivityContext.Provider value={value}>{children}</OperatorActivityContext.Provider>;
}

export function useOperatorActivity(): ActivityView {
	const activity = useContext(OperatorActivityContext);
	invariant(activity != null, "operator activity was requested outside its pane");
	return activity;
}
