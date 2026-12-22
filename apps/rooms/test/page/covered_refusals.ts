// A way back into a conversation, refused while the phone's rooms list covers it.
import type { Page } from "playwright";
import type { NoticesPage } from "./notices_fixture.tsx";
import { composerJoinRefused, directReconnectRefused } from "../../lib/text/controls.ts";
import { fail } from "../support/fail.ts";

declare const notices: NoticesPage;

const WHY = "the route broke";

export async function coveredRefusals(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
	gone: () => Promise<void>,
) {
	// A refused rejoin or reconnect is said where it was pressed, and in a
	// notice as well once the rooms list covers it.
	for (
		const [way, said] of [["#rejoin", composerJoinRefused("annex", "")], [
			"#reconnect",
			directReconnectRefused("cy", ""),
		]]
	) {
		for (const state of ["shown", "hidden"] as const) {
			await show({ rejoin: "shown" });
			await page.click(`${way} button`);
			await show({ rejoin: state });
			await page.evaluate((why) => notices.refuseActs(why), WHY);
			if (state === "hidden") await page.locator(".toast-text", { hasText: said.trim() }).waitFor();
			else {
				await page.locator(way).getByText(WHY).waitFor();
				if (await page.locator(".toast").count() > 0) fail(`a refusal in ${way} on screen was also a notice`);
			}
			await show({ rejoin: "gone" });
			await gone();
		}
	}
}
