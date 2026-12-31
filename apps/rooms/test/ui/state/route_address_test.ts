// Shared page addresses retain startup choices and omit private presentation state.
import { assertEquals } from "../../support/assert.ts";
import { opsAddressOf } from "../../../web/ui/state/operations/address.ts";
import { directoryAddress, dmAddress, roomAddress } from "../../../web/ui/state/route_address.ts";

Deno.test("shared room and directory addresses carry only the DM startup choice", () => {
	const prior = Object.getOwnPropertyDescriptor(globalThis, "location");
	Object.defineProperty(globalThis, "location", {
		configurable: true,
		value: { search: "?dm=relay&pane=settings&unrelated=private" },
	});
	try {
		assertEquals(roomAddress("lobby"), "/room/lobby?dm=relay", "room configuration");
		assertEquals(directoryAddress(), "/directory?dm=relay", "directory configuration");
		assertEquals(dmAddress("grace hopper"), "/dm/grace%20hopper?dm=relay", "direct configuration");
	} finally {
		if (prior) Object.defineProperty(globalThis, "location", prior);
		else Reflect.deleteProperty(globalThis, "location");
	}
});

Deno.test("an operations address with a malformed escape still names its page", () => {
	assertEquals(opsAddressOf("/ops/irc%20one"), { on: true, segment: "irc one", page: null });
	assertEquals(opsAddressOf("/ops/%"), { on: true, segment: "%", page: null });
});
