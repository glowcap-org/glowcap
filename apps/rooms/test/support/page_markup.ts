// A part of the page drawn to markup within a page of its own, for parts that
// raise a notice when what they are on closes.
import { createElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { RoomsStoreProvider } from "../../web/ui/state/use_state.ts";
import { RoomsStore } from "../../web/ui/state/store.ts";

export function pageMarkup(node: ReactNode): string {
	return renderToStaticMarkup(createElement(RoomsStoreProvider, { value: new RoomsStore() }, node));
}
