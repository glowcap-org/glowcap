// The bridge half of the wire contract in `protocol.ts`: the facts a bridged
// room states about the bridge behind it, and the seat lifecycle those facts
// ride on. It sits beside the core contract as `protocol_handover.ts` does,
// because its speakers have their own tree: the bridge client and the surfaces
// that draw a seat. The operator gateway speaks the generic bridge verbs in
// `bridge/gateway.ts`, so its verbs are not named here.

/** What a bridged room says about the bridge behind it, on the same tail its
 * other standing facts ride: the prefix its foreign members' names carry, and
 * the badge and sentence for one of them.
 *
 * Said once per room and not once per member, because it is true of the bridge
 * and of nobody in particular: every foreign member of one bridge is foreign
 * in the same way. A room that is not bridged says nothing and a reader sees
 * an ordinary roster. */
export const BRIDGE = "bridge";
/** A bridged room's current projection of one Rooms member onto the service it
 * bridges. The member name, the seat's phase, the name they go by over there,
 * the service, and the bridge's badge and sentence follow the display text.
 *
 * Named for the seat and not for IRC because a second bridge fills the same
 * shape. The words IRC writes into it make it read as IRC. */
export const SEAT = "seat";
/** The server-owned lifecycle of one Rooms member's projection onto a bridged
 * service. Kept beside the wire token so a bridge, the parser, and the interface
 * cannot grow different phase vocabularies.
 *
 * These are link states and not words. A bridge writes what its badge says,
 * and does not get to invent a fifth thing a member can be. */
export type SeatPhase = "rooms" | "connecting" | "linked" | "failed";
