// Settings drawn by an agent session, from read-only copies to live controls.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import { createElement } from "react";
import { pageMarkup } from "../../../support/page_markup.ts";
import { parseThread } from "../../../../lib/live/thread.ts";
import {
	THREAD_CLOSED,
	THREAD_OPEN_OPERATES,
	THREAD_OPEN_WATCHES,
	THREAD_STARTING,
} from "../../../../lib/generated/thread_sample.ts";
import {
	liveSessionPrepare,
	liveSessionPrepareNotice,
	liveSessionSettingsUnavailable,
	liveSettingNamed,
	liveSettingOn,
	liveSharedSettings,
} from "../../../../lib/text/live_opened.ts";
import { ActionRun } from "../../../../web/ui/behavior/async_action.ts";
import { menuEscape } from "../../../../web/ui/controls/Menu.tsx";
import { frameOf } from "../../../../web/ui/live/frame.ts";
import type { LiveCall } from "../../../../web/ui/live/kind.ts";
import { openedHead } from "../../../../web/ui/live/OpenedCard.tsx";
import { threadKind } from "../../../../web/ui/live/thread/kind.ts";
import { PREPARE, setBody, Setting } from "../../../../web/ui/live/thread/Settings.tsx";
import { assert, assertEquals } from "../../../support/assert.ts";
import { initializeApplication } from "../../../support/application.ts";

await initializeApplication();

const settles: LiveCall = () => Promise.resolve("");
const noop = () => {};

/** What the session's head holds beside its title: its harness and settings. */
function settingsOf(state: string, calls: boolean, readOnly = false): string {
	const frame = frameOf(
		threadKind,
		{ phase: "following", copy: { revision: "1", state }, calls },
		settles,
		null,
		readOnly,
	);
	if (frame.form !== "reading") throw new Error("the thread reads");
	return pageMarkup(openedHead(frame).settings);
}

Deno.test("a change names the setting and the value it takes, as the thread's verb reads it", () => {
	assertEquals(JSON.parse(setBody("model", "sonnet")), { id: "model", value: "sonnet" });
	assertEquals(JSON.parse(setBody("thinking", false)), { id: "thinking", value: false });
	assertEquals(JSON.parse(PREPARE), { prepare: true });
});

Deno.test("a dormant direct session offers explicit setup without a prompt or settings", () => {
	const dormant = THREAD_STARTING.replace('"harness":', '"setup":true,"shared_settings":true,"harness":');
	const parsed = parseThread(dormant);
	assert(parsed?.setup === true, "the strict thread schema keeps the dormant setup fact");
	assert(parseThread(dormant.replace('"setup":true', '"setup":"yes"')) === null, "setup is a boolean fact");
	assert(parseThread(dormant.replace('"open"', '"closed"')) === null, "a closed session cannot offer setup");
	const html = settingsOf(dormant, true);
	assert(html.includes(liveSessionPrepare) && html.includes(liveSessionPrepareNotice), html);
	assert(html.includes(liveSharedSettings), "the shared-setting scope is visible before preparation");
	assert(!html.includes('aria-haspopup="menu"') && !html.includes('role="switch"'), html);
	assert(!settingsOf(dormant, false, true).includes(liveSessionPrepare), "a read-only copy cannot offer setup");
});

Deno.test("a prepared provider with no settings says there are no choices", () => {
	const prepared = THREAD_STARTING.replace('"harness":', '"setup":false,"harness":');
	assert(settingsOf(prepared, true).includes(liveSessionSettingsUnavailable), "no provider choices");
});

Deno.test("Escape in a settings menu closes the menu and leaves the session's dialog open", () => {
	const kept: string[] = [];
	const key = (key: string) => ({
		key,
		preventDefault: () => kept.push(`${key}: kept from the dialog`),
		stopPropagation: () => kept.push(`${key}: kept from the page`),
	});
	assert(menuEscape(key("Escape")), "Escape closes the menu");
	assert(!menuEscape(key("ArrowDown")), "an arrow walks the menu");
	assertEquals(kept, ["Escape: kept from the page", "Escape: kept from the dialog"]);
});

Deno.test("a session's view names its harness and settings beside its title", () => {
	const line = settingsOf(THREAD_OPEN_OPERATES, false);
	assert(line.includes("<span>Claude Code</span>"), line);
	const model = `<span title="Model"><span class="unseen">${liveSettingNamed("Model")}</span>Opus</span>`;
	assert(line.includes(model), line);
	assert(line.includes(`<span title="Thinking">${liveSettingOn("Thinking")}</span>`), line);
});

Deno.test("a reader whose share operates changes each setting through its control, and a copy outside a line offers none", () => {
	const operates = settingsOf(THREAD_OPEN_OPERATES, true);
	const model = `aria-haspopup="menu" aria-expanded="false"><span class="unseen">${
		liveSettingNamed("Model")
	}</span><span class="live-setting-value">Opus</span><span class="clamp-chevron" aria-hidden="true"></span></button>`;
	assert(operates.includes(model), operates);
	const toggle = `role="switch" class="live-setting" aria-checked="true" aria-label="Thinking">${
		liveSettingOn("Thinking")
	}</button>`;
	assert(operates.includes(toggle), "a toggle is a switch named by its setting, so its state is heard once");
	for (const state of [THREAD_OPEN_WATCHES, THREAD_CLOSED]) {
		const offered = settingsOf(state, true);
		assert(!offered.includes('aria-haspopup="menu"') && !offered.includes('role="switch"'), offered);
		assert(offered.includes("Opus"), offered);
	}
});

Deno.test("a setting whose change is pending refuses a press and keeps the keyboard on it", () => {
	const settings = parseThread(THREAD_OPEN_OPERATES)?.settings ?? [];
	const press = new ActionRun<[body: string]>(() => () => new Promise(() => {}), noop);
	void press.run(setBody("model", "sonnet"));
	assert(press.busy, "the change is pending");
	const drawn = settings.map((setting) => pageMarkup(createElement(Setting, { setting, press: press.view() })));
	assert(drawn.length === 2, "the sample holds a choice and a toggle");
	for (const html of drawn) {
		// A disabled control would drop the focus of the reader who pressed it.
		assert(html.includes('aria-disabled="true"') && !html.includes('disabled=""'), html);
	}
});

Deno.test("an open session keeps the model trigger and thinking switch while its control is temporarily absent", () => {
	const settings = parseThread(THREAD_OPEN_OPERATES)?.settings ?? [];
	const drawn = settings.map((setting) =>
		pageMarkup(createElement(Setting, { setting, press: null, keepControl: true }))
	);
	assert(drawn.length === 2, "the sample holds a choice and a toggle");
	assert(drawn[0].includes('aria-haspopup="menu"') && drawn[0].includes("Opus"), drawn[0]);
	assert(drawn[1].includes('role="switch"') && drawn[1].includes('aria-checked="true"'), drawn[1]);
	for (const html of drawn) {
		assert(html.includes('aria-disabled="true"') && !html.includes('disabled=""'), html);
		assert(
			!html.includes("data-setting-pending"),
			"the session is reacquiring its control, not changing a setting",
		);
	}
});
