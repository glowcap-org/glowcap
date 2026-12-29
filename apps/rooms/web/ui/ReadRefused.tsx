// What the page could not read: why, and the button that asks again.

import { partTryAgain } from "../../lib/text/page.ts";
import { Button } from "./Button.tsx";
import { Said } from "./Said.tsx";

export function ReadRefused(
	{ id, why, reading, again }: { id?: string; why: string; reading: boolean; again: () => void },
) {
	return (
		<>
			<Said id={id} kind="failure">{why}</Said>
			<div className="actions">
				<Button variant="quiet" busy={reading} onClick={again}>{partTryAgain}</Button>
			</div>
		</>
	);
}
