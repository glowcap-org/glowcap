// The part of the server cards that more than one of them loads late.
import { kept } from "../behavior/lazy.ts";

/** The form that chooses a Rooms server and the act that removes a chosen one, in
 * the dialog that asks for one. */
export const loadServerChoice = kept(() => import("./ServerChoice.tsx"));
