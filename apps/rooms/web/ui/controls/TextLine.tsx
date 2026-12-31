import type { ComponentPropsWithoutRef } from "react";
import { classNames } from "./classes.ts";
import { useTextArrival } from "../behavior/text_arrival.ts";

/** Copy at a fixed place in a form or panel. Guidance takes the maintainer's
 * voice. Use `reveal` when this line appears on its own after the panel opens. */
export function TextLine(
	{ children, className = "hint", guidance = false, reveal = false, ...paragraph }: ComponentPropsWithoutRef<"p"> & {
		guidance?: boolean;
		reveal?: boolean;
	},
) {
	const ref = useTextArrival<HTMLParagraphElement>(children, reveal);
	return <p {...paragraph} className={classNames(className, guidance && "guidance")} ref={ref}>{children}</p>;
}
