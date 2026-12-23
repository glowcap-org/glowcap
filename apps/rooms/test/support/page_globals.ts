// The page globals a committed move reads: its location, history and document,
// with the number of reloads it asked for.

/** Stand `value` in for `target[key]` until disposed. */
export function replacing(target: object, key: string, value: unknown): Disposable {
	const prior = Object.getOwnPropertyDescriptor(target, key);
	Object.defineProperty(target, key, { configurable: true, value });
	return {
		[Symbol.dispose]() {
			if (prior != null) Object.defineProperty(target, key, prior);
			else Reflect.deleteProperty(target, key);
		},
	};
}

/** What the router keeps on a history entry: how far along the page's own
 * history it stands, and the key of the move that made it. */
export const PAGE_STATE = { idx: 3, key: "chosen" };

/** Run `run` with those globals faked, and restore them after. `kept` is the
 * history state the router left there, as the last replacement leaves it. */
export async function withPageGlobals(
	run: (reloads: () => number, kept: () => unknown) => Promise<void>,
): Promise<void> {
	let reloads = 0;
	const history = { state: PAGE_STATE as unknown, replaceState: (state: unknown) => void (history.state = state) };
	using _location = replacing(globalThis, "location", {
		pathname: "/",
		href: "https://rooms.test/",
		reload: () => reloads++,
	});
	using _history = replacing(globalThis, "history", history);
	// A page a Rooms server sent: it carries no host mark, so it reloads in place.
	using _document = replacing(globalThis, "document", {
		baseURI: "https://rooms.test/",
		querySelector: () => null,
	});
	await run(() => reloads, () => history.state);
}
