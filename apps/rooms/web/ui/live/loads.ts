// The part of a live object that more than one place loads late.
import { kept } from "../behavior/lazy.ts";

/** The views of the objects a line links, which wait for the first such line. */
export const loadLiveLine = kept(() => import("./LiveLine.tsx"));
