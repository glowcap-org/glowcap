// Moves between addresses, for code that runs before the routes have loaded.
//
// `main.tsx` builds the browser controller before a session exists. The router
// loads with the app, and `routes.tsx` installs these functions then. Until
// then a navigate is a programming error: setup never changes the address, it
// reloads.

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
