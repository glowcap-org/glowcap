import { PageTyping } from "./lines/peer_typing.ts";
import type { RoomsSession } from "./session.ts";
// One page owns presentation and handles to the Rust application. Connections,
// members, recordings and protocol capabilities belong to that application.
import { OpenSession } from "../state/open_session.ts";
import { RoomsStore } from "../state/store.ts";
import { UnsavedForms } from "../state/view/unsaved_forms.ts";

export interface RoomsTabParts {
	readonly typing: PageTyping;
	readonly open: OpenSession;
	readonly store: RoomsStore;
	readonly unsavedForms: UnsavedForms;
	session: RoomsSession | null;
}
export class RoomsTab implements RoomsTabParts {
	readonly typing = new PageTyping();
	readonly open = new OpenSession();
	readonly store = new RoomsStore();
	readonly unsavedForms = new UnsavedForms();
	session: RoomsSession | null = null;
}
