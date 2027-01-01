// The Rooms fleet's coherent runtime posture.
//
// This is a pure options factory, so every TypeScript Rooms Host receives the
// same pair without putting CapTP or codec constants in the room protocol
// vocabulary.

import type { HostOptions } from "@glowcap/runtime";

export type RoomsHostPosture = "full" | "interop";

export function roomsHostOptions(posture: RoomsHostPosture = "full"): HostOptions {
	return posture === "full" ? { profile: "glowcap", features: "full" } : { profile: "interop", features: "baseline" };
}
