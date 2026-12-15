// The operator accepts the room under the same session access that registered
// the nickname. The same session then accepts a second offer under its saved
// directory policy while the operator browser is closed.
import type { Browser, Page } from "playwright";
import { joinAs } from "../support/join.ts";
import { makeRoom } from "../support/private_room_page.ts";
import { startBot } from "../support/agent_bot.ts";
import { stopOwned } from "../support/children.ts";
import { say } from "./harness.ts";

export async function provePrivateBotInvitation(
	browser: Browser,
	operator: Page,
	httpPort: number,
	state: string,
	botLink: string,
	enableAutomatic: () => Promise<void>,
) {
	const inviter = await joinAs(browser, httpPort, "inviter");
	try {
		await makeRoom(inviter, "member-review", true);
		await say(inviter, "/invite scout");
		await operator.locator(".inviterow .room-open").click({ timeout: 30_000 });
		await inviter.locator('#members li:has-text("scout")').waitFor({ timeout: 30_000 });
		await enableAutomatic();
		await operator.context().close();
		await makeRoom(inviter, "unattended-review", true);
		await say(inviter, "/invite scout");
		await inviter.locator('#members li:has-text("scout")').waitFor({ timeout: 30_000 });

		const link = state + "/bot-link";
		await Deno.writeTextFile(link, botLink, { mode: 0o600 });
		// Only the agent is scripted. The bot still has to attach, receive the
		// mention and deliver the final answer with its own grant.
		const answer = "Private handoff confirmed.";
		const bot = await startBot(state, link);
		try {
			await say(inviter, "@scout reply:" + answer);
			await inviter.getByText(answer, { exact: true }).waitFor({ timeout: 20_000 });
		} finally {
			await stopOwned(bot);
		}
	} finally {
		await inviter.context().close();
	}
}
