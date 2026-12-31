// The parts of Operations that more than one place loads late.
import { kept } from "../behavior/lazy.ts";

export const loadOpsPage = kept(() => import("./OpsPage.tsx"));

export const loadOperatorBody = kept(() => import("./Operator.tsx"));

export const loadDiagnosticsPane = kept(() => import("./Diagnostics.tsx"));
