// The links to the operations capabilities this session holds, read and
// replaced as one text. Settings edits it.
import { projectedError } from "../../../../../lib/error_codes.ts";
import { managedSessionText as managedText } from "../../../../../lib/text/managed_session.ts";
import { LocalRefusal, refusalText } from "../../../../../lib/text/failure.ts";
import type { OperationsCapability } from "../../../application_data.ts";
import type { RoomsOperationsController } from "../../../controller/session.ts";
import { formatOpsBundle, parseOpsBundleDraft } from "../../../ops/bundle.ts";
import { OPS_CATALOG } from "../../../ops/catalog.ts";
import type { RoomsPageContext } from "../../../page.ts";
import * as store from "../../../store.ts";
import { OperationsAcquisitionRefused } from "../changes/acquisition.ts";
import { type Coordinate, fieldKey, type WorkspaceIntent } from "../model.ts";
import type { OperationsSession } from "./operations.ts";
import { operationHolding, operationKind } from "./operations_selection.ts";

export function managedOpsBundle(
	projection: RoomsPageContext["projection"],
	session: OperationsSession,
): Pick<RoomsOperationsController, "watchOpsBundle" | "readOpsBundle" | "replaceOpsBundle"> {
	async function readBundle(intent = session.current?.intent): Promise<string> {
		const entries = new Map<OperationsCapability, string>();
		for (const cap of ["operator", "listeners", "diagnostics", "irc", "trace", "peering"] as const) {
			const row = operationHolding(intent, cap);
			if (row != null) {
				const uri: string | null = await session.request((workspace) =>
					workspace.custodyRecipe(JSON.stringify(row.coordinate))
				);
				if (uri == null) throw new LocalRefusal("capability-unsavable", { cause: cap });
				entries.set(cap, uri);
			}
		}
		return formatOpsBundle(entries);
	}
	return {
		watchOpsBundle: (changed) => {
			let previous = JSON.stringify([session.current?.intent.operators, session.current?.intent.operations]);
			return session.subscribe(() => {
				const next = JSON.stringify([session.current?.intent.operators, session.current?.intent.operations]);
				if (previous !== next) {
					previous = next;
					void Promise.resolve(changed()).catch((error) =>
						store.noteTrouble(projection, managedText.operationsInventory, refusalText(error))
					);
				}
			});
		},
		readOpsBundle: readBundle,
		replaceOpsBundle: async (raw) => {
			const snapshot = await session.candidateBeforeSending();
			const previous = await readBundle(snapshot.intent);
			try {
				const entries = parseOpsBundleDraft(raw);
				const original = {
					operators: snapshot.intent.operators,
					operations: (snapshot.intent.operations ?? []).filter((row) => row.connection == null),
				};
				const operations: NonNullable<WorkspaceIntent["operations"]> = [];
				const replacement: Pick<WorkspaceIntent, "operators" | "operations"> = { operators: [], operations };
				const previousEntries = parseOpsBundleDraft(previous);
				const imports: { coordinate: Coordinate; uri: string }[] = [];
				for (const [cap, uri] of entries) {
					const unchanged = previousEntries.get(cap) === uri ? operationHolding(snapshot.intent, cap) : null;
					const coordinate: Coordinate = unchanged?.coordinate ?? {
						role: cap === "operator" ? "operator" : "operations",
						key: fieldKey(),
					};
					if (cap === "operator") replacement.operators.push(coordinate.key);
					else operations.push({ kind: operationKind(cap), handle: coordinate });
					if (unchanged == null) imports.push({ coordinate, uri });
				}
				await session.actions.operations(original, replacement, imports);
				return { bundle: raw, failures: [] };
			} catch (error) {
				if (error instanceof OperationsAcquisitionRefused) {
					const failures = error.failures.map(({ capability, reason, advice, failure }) => ({
						capability,
						reason: advice == null ? refusalText(projectedError(failure, reason)) : `${advice} (${reason})`,
					}));
					// The draft may be repaired or discarded. Its exact refusal
					// remains in the existing bounded browser journal for inspection.
					for (const failure of failures) {
						store.noteTrouble(projection, OPS_CATALOG[failure.capability].label, failure.reason);
					}
					return {
						bundle: previous,
						failures,
					};
				}
				return { bundle: previous, failures: [{ capability: null, reason: refusalText(error) }] };
			}
		},
	};
}
