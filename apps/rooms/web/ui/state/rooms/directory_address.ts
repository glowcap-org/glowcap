// Page-address presentation. Rust owns directory connections and their lifetime.
import type { DirId } from "../../rust/directory_id.ts";
import { directoryId } from "../../rust/application.ts";
import type { RoomsStore } from "../store.ts";
import type { DirView } from "./directory.ts";
import type { Given } from "../joining/intent.ts";

/** The address a directory is reached at, as a link that leaves the page says
 * it: its address, or its id while no address is known. */
export function dirAddress(dirs: ReadonlyMap<DirId, DirView>, id: DirId): string {
	return dirs.get(id)?.address || id;
}

export function actAddress(store: RoomsStore, given: Given<string>): Given<string> {
	if (given.value.trim() === "") return given;
	const known = directoryId(given.value);
	if (known == null) return given;
	if (known === store.get().homeDirectory) return { ...given, value: "" };
	return { ...given, value: store.get().dirs.get(known)?.address ?? given.value };
}
