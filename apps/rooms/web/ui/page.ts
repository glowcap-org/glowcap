import type { ManagedRoomsSession } from "./session/managed/session.ts";
// One page owns presentation and handles to the Rust application. Connections,
// members, recordings and protocol capabilities belong to that application.
import { PageTyping } from "./content/typing.ts";
import { ControllerSelection } from "./controller/selection.ts";
import { PageProjection } from "./store/projection.ts";
import { UnsavedForms } from "./behavior/unsaved_forms.ts";

export interface RoomsPageContext {
	readonly typing: PageTyping;
	readonly controllerSelection: ControllerSelection;
	readonly projection: PageProjection;
	readonly unsavedForms: UnsavedForms;
	managedSession: ManagedRoomsSession | null;
}
export class RoomsPage implements RoomsPageContext {
	readonly typing = new PageTyping();
	readonly controllerSelection = new ControllerSelection();
	readonly projection = new PageProjection();
	readonly unsavedForms = new UnsavedForms();
	managedSession: ManagedRoomsSession | null = null;
}
