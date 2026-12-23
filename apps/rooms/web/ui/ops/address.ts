// Where an address stands in the /ops namespace: not in it at all, on the
// index, on a pane's segment, or on a page under one. `App` reads this to decide what the content cell
// draws. The route owns what standing there does.

export function opsAddressOf(
	pathname: string,
): { on: false } | { on: true; segment: string | null; page: string | null } {
	const at = /^\/ops(?:\/([^/]+)(?:\/(.+?))?)?\/?$/.exec(pathname);
	if (at === null) return { on: false };
	const word = (part: string | undefined) => part === undefined ? null : decodeURIComponent(part);
	return { on: true, segment: word(at[1]), page: word(at[2]) };
}
