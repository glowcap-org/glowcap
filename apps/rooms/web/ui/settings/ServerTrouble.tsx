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
import { partTryAgain } from "../../../lib/text/page.ts";
import { Button, ButtonLink } from "../Button.tsx";
import { Refusal } from "../Refusal.tsx";
import { serverName } from "../server_name.ts";
import type { ServerTrouble as Trouble } from "../server_probe.ts";

function words(trouble: Trouble, base: string): ServerTroubleSaid {
	switch (trouble.kind) {
		case "redirected":
			return serverRedirected;
		case "hidden":
			return serverHidden(location.origin);
		case "refused":
			return serverRefused(trouble.status);
		case "unreachable":
			return serverUnreachable(serverName(base));
		case "timedOut":
			return serverTimedOut(serverName(base));
		case "blocked":
			return serverBlocked(trouble.permission);
		case "insecure":
			return serverInsecure;
		case "elsewhere":
			return serverElsewhere;
	}
}

/** `retry` is the act that asks the server again, where no control beside
 * this one does. */
export function ServerTrouble(
	{ id, base, trouble, retry }: {
		id: string;
		base: string;
		trouble: Trouble;
		retry?: { readonly busy: boolean; readonly run: () => void };
	},
) {
	const { said, next, open } = words(trouble, base);
	return (
		<Refusal id={id} kind="warning" said={said} next={next}>
			{(retry != null || open != null) && (
				<>
					{retry != null && (
						<Button variant="quiet" busy={retry.busy} onClick={retry.run}>{partTryAgain}</Button>
					)}
					{open != null && <ButtonLink href={base}>{open}</ButtonLink>}
				</>
			)}
		</Refusal>
	);
}
