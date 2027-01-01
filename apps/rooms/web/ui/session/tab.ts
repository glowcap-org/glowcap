// One page owns presentation and handles to the Rust application. Connections,
// members, recordings and protocol capabilities belong to that application.
import { PageTyping } from "./lines/peer_typing.ts";
import type { RoomsSession } from "./session.ts";
import { OpenSession } from "../state/open_session.ts";
import { RoomsStore } from "../state/store.ts";
import { UnsavedForms } from "../state/view/unsaved_forms.ts";

export class RoomsTab {
	readonly typing = new PageTyping();
	readonly openSession = new OpenSession();
	readonly store = new RoomsStore();
	readonly unsavedForms = new UnsavedForms();
	session: RoomsSession | null = null;
}
