// Why this page could not use a Rooms server, and the way past it: the same
// words on the server's card and under Test.

import {
	serverBlocked,
	serverElsewhere,
	serverHidden,
	serverInsecure,
	serverRedirected,
	serverRefused,
	serverTimedOut,
	type ServerTroubleSaid,
	serverUnreachable,
} from "../../../lib/text/settings.ts";
import { useFocusAfter } from "../focus_after.ts";
import { partTryAgain } from "../../../lib/text/page.ts";
import { Button, ButtonLink } from "../Button.tsx";
import { Refusal } from "../Refusal.tsx";
import type { ServerTrouble as Trouble } from "../server_probe.ts";

export function troubleSaid(trouble: Trouble): ServerTroubleSaid {
	switch (trouble.kind) {
		case "redirected":
			return serverRedirected;
		case "hidden":
			return serverHidden(location.origin);
		case "refused":
			return serverRefused(trouble.status);
		case "unreachable":
			return serverUnreachable;
		case "timedOut":
			return serverTimedOut;
		case "blocked":
			return serverBlocked(trouble.permission);
		case "insecure":
			return serverInsecure;
		case "elsewhere":
			return serverElsewhere;
	}
}

/** `retry` is the act that asks the server again, where no control beside
 * this one does. When its answer clears the trouble, focus left on this block
 * goes to `next`, the id of the control that stays. */
export function ServerTrouble(
	{ id, base, trouble, retry }: {
		id: string;
		base: string;
		trouble: ServerTroubleSaid;
		retry?: { readonly busy: boolean; readonly run: () => void; readonly next: string };
	},
) {
	const { said, next, open } = trouble;
	const again = useFocusAfter(retry?.next);
	return (
		<Refusal id={id} kind="warning" said={said} next={next}>
			{(retry != null || open != null) && (
				<>
					{retry != null && (
						<Button ref={again} variant="quiet" busy={retry.busy} onClick={retry.run}>
							{partTryAgain}
						</Button>
					)}
					{open != null && <ButtonLink href={base}>{open}</ButtonLink>}
				</>
			)}
		</Refusal>
	);
}
