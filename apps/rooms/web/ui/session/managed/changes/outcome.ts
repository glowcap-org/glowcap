import { refusalText } from "../../../../../lib/text/failure.ts";

/** Settle managed work into the controller convention: an empty string is
 * success and any other string is the refusal. */
export async function outcome(work: () => Promise<unknown>): Promise<string> {
	try {
		await work();
		return "";
	} catch (error) {
		return refusalText(error);
	}
}
