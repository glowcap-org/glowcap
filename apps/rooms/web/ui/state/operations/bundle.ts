// Editable form values projected from the shared Rust bundle grammar.
import { invariant } from "../../../../lib/invariant.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import * as z from "zod/mini";
import { applicationModule } from "../../rust/application.ts";
import { OPERATIONS_CAPABILITIES, type OperationsCapability } from "../../../../lib/generated/application_data.ts";

export type OpsBundleDraft = ReadonlyMap<OperationsCapability, string>;
type Checked = { entries: [OperationsCapability, string][]; ready: boolean; formatted: string };

/** The bundle grammar is Rust's. An answer outside it is a defect in the
 * shared build, never a draft. */
const CheckedSchema: z.ZodMiniType<Checked> = z.object({
	entries: z.array(z.tuple([
		z.custom<OperationsCapability>((value) => (OPERATIONS_CAPABILITIES as readonly unknown[]).includes(value)),
		z.string(),
	])),
	ready: z.boolean(),
	formatted: z.string(),
});

function prove(encoded: string): Checked {
	const parsed = z.safeParse(CheckedSchema, JSON.parse(encoded));
	if (!parsed.success) {
		invariant(
			false,
			`the Rooms application answered an invalid operations bundle:\n${z.prettifyError(parsed.error)}`,
		);
	}
	return parsed.data;
}
export function parseOpsBundleDraft(raw: string): OpsBundleDraft {
	const application = applicationModule();
	let encoded: string;
	try {
		encoded = application.operationsBundleDraft(raw);
	} catch (cause) {
		if (cause instanceof WebAssembly.RuntimeError) throw cause;
		throw new LocalRefusal("capability-set-unreadable", { cause });
	}
	return new Map(prove(encoded).entries);
}
function project(draft: OpsBundleDraft): Checked {
	return prove(applicationModule().operationsBundleEntries(JSON.stringify([...draft])));
}
export function formatOpsBundle(draft: OpsBundleDraft): string {
	return project(draft).formatted;
}
/** Whether `draft` is a complete bundle. An entry the grammar refuses makes
 * the draft not ready. A missing module, a trap, or an answer outside the
 * grammar is a fault and throws. */
export function opsBundleReady(draft: OpsBundleDraft): boolean {
	const application = applicationModule();
	let encoded: string;
	try {
		encoded = application.operationsBundleEntries(JSON.stringify([...draft]));
	} catch (error) {
		if (error instanceof WebAssembly.RuntimeError) throw error;
		return false;
	}
	return prove(encoded).ready;
}
