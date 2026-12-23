// A record's card grows from where its wait ended, and its title fades in,
// whether the card was mounted by the press or by the pointer before it.
import type { Page } from "playwright";
import type { NoticesPage } from "./notices_fixture.tsx";
import { fail } from "../support/fail.ts";

declare const notices: NoticesPage;

export async function cardGrowth(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
) {
	for (const reached of [false, true]) {
		if (reached) await show({ growth: { open: false, form: "waiting" } });
		await show({ growth: { open: true, form: "waiting" } });
		await page.locator("dialog[open] .modal-card").waitFor();
		const moved = await page.evaluate(() => {
			notices.show({ growth: { open: true, form: "reading" } });
			const card = document.querySelector("dialog[open] .modal-card")!;
			const targets = card.getAnimations({ subtree: true })
				.filter((animation) => !(animation instanceof CSSAnimation || animation instanceof CSSTransition))
				.map(({ effect }) => (effect as KeyframeEffect).target);
			const title = card.querySelector(".modal-head h2");
			return { title: targets.includes(title), card: targets.some((target) => target !== title) };
		});
		const how = reached ? "mounted before it opened" : "mounted by the press";
		if (!moved.title) fail(`the title of a card ${how} did not fade in with its record`);
		if (!moved.card) fail(`a card ${how} jumped to its record's size`);
		await show({ growth: null });
	}
}
