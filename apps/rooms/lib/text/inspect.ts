// The Inspect page: each list it reads, what it is, and what an empty one
// says. Inspect sees that a thing exists, never the thing.

import { operatorLinksTitle, operatorNamesLead, operatorNamesTitle, operatorSessionsTitle } from "./ops.ts";
import type { OpsInspectSection } from "./ops.ts";

export const inspectLinks: OpsInspectSection = {
	title: operatorLinksTitle,
	lead: "Durable room entry links this directory publishes. Inspect sees that a link stands, never the link.",
	empty: "This directory publishes no durable room entry link.",
};
export const inspectRegistrations: OpsInspectSection = {
	title: operatorNamesTitle,
	lead: operatorNamesLead,
	empty: "No nickname is registered here.",
};
export const inspectSessions: OpsInspectSection = {
	title: operatorSessionsTitle,
	lead: "The peer sessions this directory is holding open, by what carries each one.",
	empty: "No other peer sessions are active.",
};
export const inspectRooms: OpsInspectSection = {
	title: "Rooms",
	lead: "Every room this directory holds, listed or private.",
	empty: "This directory holds no rooms.",
};
export const inspectOccupants: OpsInspectSection = {
	title: "Who is in a room",
	lead: "Each membership a room holds.",
	empty: "Nobody is in a room right now.",
};
export const inspectModerators: OpsInspectSection = {
	title: "Room moderators",
	lead: "Whether a moderator link has been issued, never the link itself.",
	empty: "This server owns no rooms right now.",
};
export const inspectBootstrap: OpsInspectSection = {
	title: "Published bootstrap",
	lead: "What this directory answers to on the wire.",
	empty: "This directory publishes no bootstrap.",
};
export const inspectTrouble: OpsInspectSection = {
	title: "Directory trouble",
	lead: "Recent failures the server recorded while it ran.",
	empty: "No trouble reported.",
};
