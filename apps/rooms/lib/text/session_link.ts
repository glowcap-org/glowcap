// What a screen that takes a session link says of one that is not a session link.
// It loads with the first such screen.

/** What a session capability has to look like before it is worth trying.
 *
 * The establishment screen and the Settings attach card both ask this first.
 * It catches the two mistakes readers make, and neither is worth a round trip
 * to the peer. The parser's own answer is `UriParseError`, which does not say
 * which of a reader's several ocapn:// strings to use. */
export function sessionCapabilityRefusal(capability: string): string {
	if (capability === "") return "";
	if (!capability.startsWith("ocapn://")) return "That doesn’t look like a session link. They start with ocapn://.";
	if (!capability.includes("/s/")) {
		return "That’s a server address, not a session link. " +
			"A session link has /s/ in it, after the address.";
	}
	return "";
}
