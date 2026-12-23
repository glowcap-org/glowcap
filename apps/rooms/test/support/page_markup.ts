// A part of the page drawn to markup within a page of its own, for parts that
// raise a notice when what they are on closes.
import { createElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { RoomsProjectionProvider } from "../../web/ui/hooks.ts";
import { PageProjection } from "../../web/ui/store/projection.ts";

export function pageMarkup(node: ReactNode): string {
	return renderToStaticMarkup(createElement(RoomsProjectionProvider, { value: new PageProjection() }, node));
}
