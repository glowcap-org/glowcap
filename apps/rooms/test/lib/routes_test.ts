// What a browser and a pasted link read as doors, and how Rooms sturdyrefs and cleartext profiles parse.
import { DURABLE_SWISS_ENTROPY_BYTES, formatLocatorUri, parseLocator } from "@glowcap/runtime";
import { roomsIdentityRoute } from "../support/routes.ts";
import { BROWSER_OWN_DOORS } from "../../lib/doors.ts";
import { HINT_RENDEZVOUS_RELAY } from "../support/relay_hint.ts";
import { TRANSPORT_NOISE_RELAY } from "@glowcap/abi";
import { browserDoors, capabilityDoors } from "../../web/ui/rust/application.ts";
import { parseRoomsSturdyref } from "../../lib/peer/locator.ts";
import { formatRoomsSturdyref } from "../support/sturdyref.ts";
import { cleartextOf } from "../../lib/peer/runtime.ts";
import * as tcp from "@glowcap/tcp";
import { assert } from "../support/assert.ts";

Deno.test("a browser with no Rooms server knows which doors it opens itself", () => {
	// A relay door is one the browser's dial admits: a relay URL and the peer's
	// name, 64 hex digits on clear-keyed-relay and 128 on noise-relay.
	const key = "ab".repeat(32);
	const sealed = key + "cd".repeat(32);
	const relayDoor = `ocapn://${sealed}.noise-relay?${HINT_RENDEZVOUS_RELAY}=ws://relay.example/relay`;
	const mixed = formatLocatorUri(roomsIdentityRoute(key, [relayDoor, "ocapn://127.0.0.1%3A9301.tcp"])!);
	const seen = browserDoors(mixed);
	assert(seen?.relay?.host === "relay.example", `the relay door was read as ${seen?.relay}`);
	assert(seen.throughServer, "the TCP door needs a Rooms server");
	// The page's words name the doors the browser opens itself from
	// `BROWSER_OWN_DOORS`, and the dial decides from the Rust application, so
	// every member of the set is one the dial opens with no server.
	for (const transport of BROWSER_OWN_DOORS) {
		const name = transport === TRANSPORT_NOISE_RELAY ? sealed : key;
		const own = browserDoors(`ocapn://${name}.${transport}?${HINT_RENDEZVOUS_RELAY}=ws://relay.example/relay`);
		assert(own?.relay?.host === "relay.example" && !own.throughServer, `a ${transport} door alone needs no server`);
	}
	// The shorthand is one TCP door, a relay door the dial would refuse is no
	// door this browser opens, and text that is no address has no doors.
	const shorthand = browserDoors("127.0.0.1:9301");
	assert(shorthand?.relay === null && shorthand.throughServer, "the shorthand is one TCP door");
	assert(
		browserDoors(`ocapn://${sealed}.noise-relay`)?.relay === null,
		"a relay door with no relay cannot be opened",
	);
	assert(
		browserDoors(`ocapn://${key}.noise-relay?${HINT_RENDEZVOUS_RELAY}=ws://relay.example/relay`)?.relay === null,
		"nor a sealed door named by the key alone",
	);
	assert(
		browserDoors("ocapn://node.noise-relay?rendezvous-relay=ws://relay.example/")?.relay === null,
		"nor one with a bad key",
	);
	assert(browserDoors("") === null, "empty text is no address");
});

Deno.test("a pasted link is judged by the doors of the address it names", () => {
	const key = "cd".repeat(32);
	const relayDoor = parseLocator(
		`ocapn://${key}${key}.noise-relay?${HINT_RENDEZVOUS_RELAY}=ws://relay.example/relay`,
	);
	// A session shared from a browser is a relay door, which this browser opens
	// itself, so attaching to it needs no Rooms server.
	const shared = capabilityDoors(formatRoomsSturdyref(relayDoor, "workspace"));
	assert(shared?.relay?.host === "relay.example" && !shared.throughServer, "a relay-door link needs no server");
	// A session a server keeps is behind a door only a Rooms server opens.
	const kept = capabilityDoors(formatRoomsSturdyref(parseLocator("ocapn://offered.example.tcp"), "workspace"));
	assert(kept?.relay === null && kept.throughServer, "a TCP link needs a Rooms server");
	// Text that is not a link has no doors, and an address is not a link.
	assert(capabilityDoors("not a link") === null, "words are no link");
	assert(capabilityDoors(formatLocatorUri(relayDoor)) === null, "an address with no swiss number is no link");
});

Deno.test("a Rooms sturdyref is parsed from its canonical Swiss encoding", () => {
	const locator = parseLocator("ocapn://127.0.0.1%3A9000.tcp");
	const swiss = new Uint8Array(DURABLE_SWISS_ENTROPY_BYTES).fill(0x5a);
	const sturdyref = formatRoomsSturdyref(locator, swiss);
	assert(
		parseRoomsSturdyref(sturdyref).swissnum.every((byte, index) => byte === swiss[index]),
		"the Rooms sturdyref did not preserve its canonical Swiss bytes",
	);
});

Deno.test("a supplied locator names at most its own cleartext TCP profile", () => {
	const named = (locator: string) => cleartextOf(locator).map((profile) => profile.profile);
	assert(
		JSON.stringify(named("127.0.0.1:9000")) === JSON.stringify([tcp.plain.profile]),
		"a bare address did not name the plain profile alone",
	);
	assert(
		JSON.stringify(named("ocapn://node.clear-keyed-tcp?direct-addresses=127.0.0.1:9000")) ===
			JSON.stringify([tcp.clearKeyed.profile]),
		"a keyed locator did not name the keyed profile alone",
	);
	for (const sealed of ["ocapn://node.noise-tcp?direct-addresses=127.0.0.1:9000", "ocapn://node.iroh"]) {
		assert(named(sealed).length === 0, `${sealed} named a cleartext profile`);
	}
});
