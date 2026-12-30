// The way to sign in to a server whose reply this page could not read. The
// browser hides whether a login page caused that, so the link stands beside
// the sentence that names it as one of the causes. Signing in happens on the
// server's own page, and this page then reads with the login it left.

import { serverSignIn } from "../../../lib/text/settings.ts";

export function ServerSignIn({ base }: { base: string }) {
	return (
		<p className="hint guidance">
			<a href={base} target="_blank" rel="noreferrer">{serverSignIn}</a>
		</p>
	);
}
