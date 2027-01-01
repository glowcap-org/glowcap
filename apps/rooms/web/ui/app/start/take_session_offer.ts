// The shared session a link offers, taken out of the address before anything waits.
import { pathOffer, reloadPage } from "../../browser/base_path.ts";
import { sessionOffer, withSessionOffer } from "../../session/session_offer.ts";

function replaceAddress(url: URL): void {
	globalThis.history.replaceState(globalThis.history.state, "", url);
}

/** Restore the path a static host handed over and remove a session offer, in
 * one history replacement. The offer is a capability, so from here only this
 * start holds it. `reload` puts it back in the address first, because the
 * reloaded page has nowhere else to read it from. */
export function takeSessionOffer(): { session: string | null; reload: () => void } {
	const address = new URL(location.href);
	const at = pathOffer(address);
	const offer = sessionOffer(at ?? address);
	const rest = offer?.rest ?? at;
	if (rest != null) replaceAddress(rest);
	return {
		session: offer?.capability ?? null,
		reload: () => {
			if (offer != null) replaceAddress(withSessionOffer(new URL(location.href), offer.capability));
			reloadPage();
		},
	};
}
