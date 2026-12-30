// A bridge's operator gateway, described by the bridge and drawn by Rooms.
//
// The operator side of a bridge is no more Rooms' to invent than the identity
// side is. IRC opens a connection with a host, a port, and optional SASL, and
// leases channels beneath it. Another bridge opens something else and leases
// something else, or leases nothing at all. So the bridge describes its
// gateway (the form to open a connection, the form to add a lease under one,
// the words for both, and the current connections and their leases) and Rooms
// draws it, the same split the identity form keeps.
//
// A connection groups leases the way an IRC network groups channels. A bridge
// with no such grouping declares a lease form that asks for nothing, and a
// bridge that leases nothing declares none. What a connection reaches, and
// what a lease is called, are the bridge's words, carried and not derived.

import type { BridgeForm } from "./form.ts";

/** How a link state reads, in tones Rooms styles: settled and good, in flight,
 * failed, or idle. The bridge writes the word, and Rooms paints the tone, as it
 * does for the seat's link states. */
interface GatewayStatus {
	label: string;
	tone: "ok" | "pending" | "failed" | "idle";
}

/** One bridged resource under a connection: an IRC channel, or whatever the
 * bridge leases. */
export interface GatewayLease {
	id: string;
	title: string;
	status: GatewayStatus;
	problem: string;
	/** The Rooms room it became, when it has one. */
	roomName: string | null;
	/** The Rooms publication id of the room this lease became, when it has one.
	 * The room-moderation surface matches its own room against this to know it
	 * administers the lease behind it. Empty for a lease with no room yet. */
	publicationId: string;
}

/** One live connection the operator retains, with the leases under it. */
export interface GatewayConnection {
	id: string;
	title: string;
	/** Labeled values the bridge states about the connection, such as its
	 * endpoint or its login. */
	facts: { label: string; value: string }[];
	status: GatewayStatus;
	problem: string;
	leases: GatewayLease[];
}

/** The gateway as its bridge describes it right now. */
export interface BridgeGateway {
	/** What this gateway is and does, in the bridge's words, for the page head. */
	title: string;
	description: string;
	/** The bridge's words for a connection and a lease, singular and plural,
	 * so the page says "network"/"channel" for IRC and whatever another bridge
	 * calls its own. */
	connectionNoun: string;
	connectionNounPlural: string;
	leaseNoun: string;
	leaseNounPlural: string;
	/** The act that removes one lease. Rooms draws the button and the second
	 * step, and the bridge words them, because only the bridge knows what
	 * removing a lease costs. `say` is the whole loss sentence, `keep` the way
	 * out, and `commit` the commitment, the same three the identity form's
	 * `confirm` carries. */
	leaseRemoval: { label: string; say: string; keep: string; commit: string };
	/** Fill this to open a connection. Fill a lease form to add a lease. Both
	 * are ordinary bridge forms, drawn and split the way an identity form is. */
	connectionForm: BridgeForm;
	leaseForm: BridgeForm;
	connections: GatewayConnection[];
}
