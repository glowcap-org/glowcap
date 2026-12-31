// Imperative routing for the browser controller, without pulling the session
// shell into the boot graph.
//
// `main.tsx` builds the controller before a session exists. The address mirror
// and the router live in the established chunk, which installs these functions
// when it loads. Until then a navigate is a programming error: SessionSetup
// never changes the address, it reloads.

import { invariant } from "../../../lib/invariant.ts";

let navigate = (path: string): void => {
	invariant(false, `rooms: navigation before the session UI is established (${path})`);
};
let address = (): string => "/";
let stand = (): void => {};

export function installRouting(next: {
	navigateTo: (path: string) => void;
	addressOfActive: () => string;
	standOnActive: () => void;
}): void {
	navigate = next.navigateTo;
	address = next.addressOfActive;
	stand = next.standOnActive;
}

export function navigateTo(path: string): void {
	navigate(path);
}

export function addressOfActive(): string {
	return address();
}

export function standOnActive(): void {
	stand();
}
