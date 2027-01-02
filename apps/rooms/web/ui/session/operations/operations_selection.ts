// Custody intent owns possession. Loaded inventory is only a pane's last answer.
import type { State } from "../../state/store.ts";
import { OPERATIONS_CAPABILITIES, type OperationsCapability } from "../../../../lib/generated/application_data.ts";
import type { Committed } from "../changes/committed.ts";
import type { Coordinate, WorkspaceIntent, WorkspaceSnapshot } from "../model.ts";

export const operationKind = (cap: OperationsCapability): string => cap === "irc" ? "ircGateway" : cap;

/** The command a capability's actions run through, and the coordinate
 * encoding that command expects: `operator` takes the bare coordinate key,
 * while the shared `operations` command takes the full coordinate. */
export function operationCommand(
	cap: OperationsCapability,
	row: { coordinate: Coordinate },
): { name: "operator" | "operations"; coordinate: string } {
	return cap === "operator"
		? { name: "operator", coordinate: JSON.stringify(row.coordinate.key) }
		: { name: "operations", coordinate: JSON.stringify(row.coordinate) };
}

export function operationSelection(intent: WorkspaceIntent | undefined, cap: OperationsCapability): string | null {
	const held = operationHolding(intent, cap);
	return held == null ? null : JSON.stringify([held.coordinate.role, held.coordinate.key, held.kind]);
}

export function operationHolding(
	intent: WorkspaceIntent | undefined,
	cap: OperationsCapability,
): { coordinate: Coordinate; kind?: string } | null {
	if (cap === "operator") {
		const key = intent?.operators[0];
		return key == null ? null : { coordinate: { role: "operator", key } };
	}
	const row = intent?.operations?.find((row) => row.kind === operationKind(cap));
	return row == null ? null : { coordinate: row.handle, kind: row.kind };
}

/** Replace the selection and everything read through it in one publication.
 * A reader must never pair the incoming link with the previous inventory. */
export function projectOperations(
	now: Readonly<State>,
	intent: WorkspaceIntent | undefined,
	patch: Partial<State>,
): void {
	for (const cap of OPERATIONS_CAPABILITIES) {
		const selection = operationSelection(intent, cap);
		if (now.opsSelections[cap] === selection) continue;
		patch.opsSelections = { ...patch.opsSelections ?? now.opsSelections, [cap]: selection };
		if (now.opsHeld[cap] !== (selection !== null)) {
			patch.opsHeld = { ...patch.opsHeld ?? now.opsHeld, [cap]: selection !== null };
		}
		patch[cap] = null;
		if (cap === "operator") {
			patch.deploymentAsked = null;
			patch.deploymentShown = null;
		}
		if (now.opsDirs[cap] != null) {
			const dirs = { ...patch.opsDirs ?? now.opsDirs };
			delete dirs[cap];
			patch.opsDirs = dirs;
		}
		if (now.opsRefused[cap] != null) {
			const refused = { ...patch.opsRefused ?? now.opsRefused };
			delete refused[cap];
			patch.opsRefused = refused;
		}
		if (now.opsReading[cap]) patch.opsReading = { ...patch.opsReading ?? now.opsReading, [cap]: false };
	}
}

/** A connection's selection ends with the act on it. The retire is the act's
 * own finish, so a loss runs it again over the next link, which reads the
 * selection first: one already gone sends nothing, and a retire that went
 * through on the lost link loses to the session's revision fence if it was
 * sent twice. A selection the session could not be read for stays, and the
 * next act on that connection finds and uses it. */
export async function retireConnection(after: Committed, handle: Coordinate): Promise<void> {
	const retired = await after.readOr<WorkspaceSnapshot | null>(null, (reads) => reads.candidateNow());
	if (retired == null) return;
	const held = retired.intent.operations ?? [];
	const remaining = held.filter((entry) => entry.handle.key !== handle.key || entry.handle.role !== handle.role);
	if (remaining.length === held.length) return;
	retired.intent.operations = remaining;
	await after.replace(retired);
}
