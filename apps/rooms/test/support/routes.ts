import {
	formatLocatorUri,
	HINT_ALT_LOCATORS,
	HINT_VIA,
	type Locator,
	parseLocator,
	stringHint,
	TRANSPORT_CLEAR_KEYED_RELAY,
	TRANSPORT_CLEAR_KEYED_TCP,
	TRANSPORT_ID,
	TRANSPORT_IROH,
	TRANSPORT_NOISE_RELAY,
	TRANSPORT_NOISE_TCP,
	TRANSPORT_ONION,
	TRANSPORT_TCP,
	TRANSPORT_WEBRTC,
} from "@glowcap/runtime";
import { roomsLocator } from "../../lib/peer/locator.ts";

const ROUTE_ORDER = [TRANSPORT_WEBRTC, TRANSPORT_IROH, TRANSPORT_NOISE_RELAY, TRANSPORT_NOISE_TCP] as const;
const FALLBACK_ORDER = [
	TRANSPORT_ONION,
	TRANSPORT_TCP,
	TRANSPORT_CLEAR_KEYED_TCP,
	TRANSPORT_CLEAR_KEYED_RELAY,
] as const;

/** The Host key a proving route names. A sealed route proves it through a
 * sealed name, whose first 64 digits are the key (ADR-0082). */
function provedKey(route: Locator): string | null {
	if (route.transport !== TRANSPORT_NOISE_RELAY && route.transport !== TRANSPORT_NOISE_TCP) return route.designator;
	return route.designator.length === 128 ? route.designator.slice(0, 64) : null;
}

/** Compose the identity-first location a Rooms host may advertise.
 *
 * Key-proving listeners establish the identity. Baseline listeners remain weak
 * handoff fallbacks for peers that do not speak the route vocabulary. One
 * proving route without added reachability stays a concrete locator. */
export function roomsIdentityRoute(hostKey: string, locatorUris: readonly string[]): Locator | null {
	const byTransport = new Map<string, Locator>();
	for (const uri of locatorUris) {
		let route: Locator;
		try {
			route = roomsLocator(uri);
		} catch {
			continue;
		}
		const strong = ROUTE_ORDER.includes(route.transport as (typeof ROUTE_ORDER)[number]);
		const weak = FALLBACK_ORDER.includes(route.transport as (typeof FALLBACK_ORDER)[number]);
		if (!strong && !weak) continue;
		if (strong && provedKey(route) !== hostKey) continue;
		byTransport.set(route.transport, route);
	}
	const routes = ROUTE_ORDER.flatMap((transport) => {
		const route = byTransport.get(transport);
		return route === undefined ? [] : [route];
	});
	const fallbacks = FALLBACK_ORDER.flatMap((transport) => {
		const route = byTransport.get(transport);
		return route === undefined ? [] : [route];
	});
	if (routes.length === 0 || routes.length + fallbacks.length < 2) return null;
	const hints = new Map([[HINT_VIA, routes.map(formatLocatorUri).join("|")]]);
	if (fallbacks.length > 0) hints.set(HINT_ALT_LOCATORS, fallbacks.map(formatLocatorUri).join("|"));
	return {
		transport: TRANSPORT_ID,
		designator: hostKey,
		hints,
		hintWireForm: "map",
	};
}

/** The concrete locators a location opens into: the location itself, unless
 * it is an identity route, whose proving routes and fallbacks are its doors,
 * in the order the route lists them. A door that does not parse is left out
 * rather than failing the rest. */
export function roomsIdentityDoors(location: Locator): Locator[] {
	if (location.transport !== TRANSPORT_ID) return [location];
	const doors: Locator[] = [];
	for (const name of [HINT_VIA, HINT_ALT_LOCATORS]) {
		for (const uri of (stringHint(location, name) ?? "").split("|")) {
			if (uri === "") continue;
			try {
				doors.push(parseLocator(uri));
			} catch {
				// A door the route lists in a form this reader does not parse is
				// not one this reader can open, so it is not a door for it.
			}
		}
	}
	return doors;
}
