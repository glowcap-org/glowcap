// The markup a managed session's page draws for one of its parts.
import "./match_media.ts";
import { createElement as h, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";

const { ManagedSessionProvider } = await import("../../web/ui/session/managed/context.tsx");
const { RoomsBrowserProvider } = await import("../../web/ui/controller/browser.ts");
const { createRoomsBrowserController } = await import("../../web/ui/controller/create_browser.ts");
const { ModalProvider } = await import("../../web/ui/behavior/modal.ts");
const { CommitmentProvider } = await import("../../web/ui/behavior/commitment.tsx");
const { UnsavedForms } = await import("../../web/ui/behavior/unsaved_forms.ts");
const { RoomsPage } = await import("../../web/ui/page.ts");
const { RoomsProjectionProvider } = await import("../../web/ui/hooks.ts");

export function drawnWith(session: ManagedRoomsSession, part: ReactNode): string {
	const controller = createRoomsBrowserController(
		new RoomsPage(),
		() => {},
		() => "/",
		() => Promise.resolve({ session, local: true }),
	);
	const managed = h(ManagedSessionProvider, { value: session }, part);
	const asking = h(CommitmentProvider, { unsavedForms: new UnsavedForms() }, managed);
	const browser = h(RoomsBrowserProvider, { value: controller }, h(ModalProvider, null, asking));
	return renderToStaticMarkup(h(RoomsProjectionProvider, { value: new RoomsPage().projection }, browser));
}
