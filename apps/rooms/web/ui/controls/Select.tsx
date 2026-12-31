// The choice box of a form, the other control `Field` wires. It owns the
// `field` class that draws the box, the same one `Input` wears, and the wrap
// that draws the arrow, and forwards every attribute and its options.

import type { ComponentPropsWithRef } from "react";

export function Select(select: Omit<ComponentPropsWithRef<"select">, "className">) {
	return (
		<span className="select-wrap">
			<select {...select} className="field" />
		</span>
	);
}
