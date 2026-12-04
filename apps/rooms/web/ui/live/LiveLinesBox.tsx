import type { ReactNode } from "react";

/** Where a line's views stand: under its words, or first in a line that has none. */
export function LiveLinesBox({ hasText, children }: { hasText: boolean; children: ReactNode }) {
	return <div className="live-lines" data-wordless={hasText ? undefined : ""}>{children}</div>;
}
