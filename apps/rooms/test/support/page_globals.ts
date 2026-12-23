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

/** Run `run` with those globals faked, and restore them after. */
export async function withPageGlobals(run: (reloads: () => number) => Promise<void>): Promise<void> {
	let reloads = 0;
	using _location = replacing(globalThis, "location", {
		pathname: "/",
		href: "https://rooms.test/",
		reload: () => reloads++,
	});
	using _history = replacing(globalThis, "history", { replaceState() {} });
	// A page a Rooms server sent: it carries no host mark, so it reloads in place.
	using _document = replacing(globalThis, "document", {
		baseURI: "https://rooms.test/",
		querySelector: () => null,
	});
	await run(() => reloads);
}
