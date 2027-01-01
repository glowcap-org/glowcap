// The refusals that ask a reader for another name in a directory.
import { NICK_NEEDED, NICK_NOT_ALLOWED, NICK_TAKEN, NICK_TOO_LONG } from "../../../../lib/generated/failure_codes.ts";

const REFUSED_NAMES = [NICK_NEEDED, NICK_NOT_ALLOWED, NICK_TAKEN, NICK_TOO_LONG] as const;

/** `code` when it says a directory wants another name from its reader. */
export function refusedName(code: string | undefined) {
	return REFUSED_NAMES.find((name) => name === code);
}
