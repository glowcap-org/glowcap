// The markup a managed session's page draws for one of its parts.
import "./match_media.ts";
import { createElement as h, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import type { RoomsSession } from "../../web/ui/session/session.ts";

const { SessionProvider } = await import("../../web/ui/session/context.tsx");
const { AppActsProvider } = await import("../../web/ui/state/app_acts.ts");
const { createAppActs } = await import("../../web/ui/app/create_app_acts.ts");
const { ModalProvider } = await import("../../web/ui/behavior/modal.ts");
const { CommitmentProvider } = await import("../../web/ui/behavior/commitment.tsx");
const { UnsavedForms } = await import("../../web/ui/state/view/unsaved_forms.ts");
const { RoomsTab } = await import("../../web/ui/session/tab.ts");
const { RoomsStoreProvider } = await import("../../web/ui/state/use_state.ts");

export function drawnWith(session: RoomsSession, part: ReactNode): string {
	const app = createAppActs(
		new RoomsTab(),
		() => {},
		() => "/",
		() => Promise.resolve({ session, local: true }),
	);
	const inSession = h(SessionProvider, { value: session }, part);
	const asking = h(CommitmentProvider, { unsavedForms: new UnsavedForms() }, inSession);
	const page = h(AppActsProvider, { value: app }, h(ModalProvider, null, asking));
	return renderToStaticMarkup(h(RoomsStoreProvider, { value: new RoomsTab().store }, page));
}
