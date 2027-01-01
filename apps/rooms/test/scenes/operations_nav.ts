// The complete Operations navigation under its real load: every server
// capability held together, in the header at a tablet's width and a phone's.
// Kept apart from the individual panes' product scene so the layout proof and
// its whole-capability-set cleanup remain one readable subject.

import type { Page } from "playwright";
import { saveCapabilitySet, savedCapabilityNames } from "./capability_set.ts";
import { fail } from "../support/fail.ts";
import { deployment } from "../../lib/text/deployment.ts";
import { opsPageDeployment } from "../../lib/text/ops_catalog.ts";
import { proveOperationsKeepsTypedFields } from "./operations_unsaved.ts";

interface OperationSecrets {
	listeners: string;
	diagnostics: string;
	irc: string;
	operator: string;
	peering: string;
	trace: string;
}

export async function verifyCompleteOperationsNav(tab: Page, secrets: OperationSecrets): Promise<void> {
	// These are real address destinations, not labels squeezed into the
	// Settings tab control. At every content width each remains visible in the
	// header, without overlap or a hidden horizontal scroller.
	await tab.setViewportSize({ width: 760, height: 800 });
	await tab.locator('#settingsBtn[data-size="large"]').click();
	await tab.waitForSelector("#settingsTitle");
	await tab.click("#holdingsTab");
	const capabilities = [
		["#opsListenersToggle", "ROOMS-ADMIN-LISTENERS", secrets.listeners],
		["#opsDiagnosticsToggle", "ROOMS-DIAGNOSTICS", secrets.diagnostics],
		["#opsIrcToggle", "ROOMS-IRC", secrets.irc],
		["#opsOperatorToggle", "ROOMS-OPERATOR", secrets.operator],
		["#opsPeeringToggle", "ROOMS-PEERING", secrets.peering],
		["#opsTraceToggle", "ROOMS-TRACE", secrets.trace],
	] as const;
	await tab.click("#opsCapabilitySetEditText");
	await tab.fill(
		"#opsCapabilitySet",
		capabilities.map(([, label, swiss]) => `${label} ${swiss}`).join("\n"),
	);
	await tab.click("#opsCapabilitySetEditControls");
	for (const [toggle, label] of capabilities) {
		if (await tab.getAttribute(toggle, "aria-checked") !== "true") {
			fail(`${label} did not survive the text-to-controls capability bundle switch`);
		}
	}
	await saveCapabilitySet(tab);
	for (const [toggle] of capabilities) {
		await tab.waitForFunction(
			(id) => document.querySelector(id)?.getAttribute("aria-checked") === "true",
			toggle,
			{ timeout: 15_000 },
		).catch(() => fail(`${toggle} did not retain its capability`));
	}
	if ((await savedCapabilityNames(tab)).length !== capabilities.length) {
		fail("the complete capability set was not retained");
	}
	await tab.waitForFunction(() => {
		const layer = document.querySelector<HTMLDialogElement>("dialog.modal[open]");
		return layer !== null && getComputedStyle(layer).opacity === "1";
	});
	await tab.click("#opsBtn");
	await tab.waitForSelector('#opsNav[data-count="5"]').catch(async () => {
		const state = await tab.evaluate(() => {
			const save = document.querySelector<HTMLButtonElement>("#opsCapabilitySetSave");
			return {
				path: location.pathname,
				settings: document.getElementById("settingsTitle") !== null,
				commitment: document.getElementById("settingsUnsavedTitle") !== null,
				saveDisabled: save?.disabled ?? null,
				saveBusy: save?.hasAttribute("data-busy") ?? null,
				saved: document.getElementById("opsCapabilitySetSaved")?.textContent?.trim() ?? "",
				errors: [...document.querySelectorAll(".capability-set-errors")].map((row) => row.textContent?.trim()),
			};
		});
		fail(`the complete Operations control did not navigate: ${JSON.stringify(state)}`);
	});
	await tab.waitForSelector("#holdingsPanel", { state: "detached", timeout: 5_000 })
		.catch(() => fail("Settings did not finish leaving after Operations opened"));
	const placed = () =>
		tab.evaluate(() => {
			const nav = document.getElementById("opsNav");
			const bar = nav?.closest(".topbar");
			if (nav == null || bar == null) return null;
			const bounds = nav.getBoundingClientRect();
			const items = [...nav.querySelectorAll(".ops-nav-item")].map((item) => item.getBoundingClientRect());
			const title = document.getElementById("operationsTitle")!.getBoundingClientRect();
			return {
				count: items.length,
				rows: new Set(items.map((item) => Math.round(item.top))).size,
				overlaps: items.some((item, at) =>
					items.slice(at + 1).some((next) =>
						item.left < next.right && next.left < item.right && item.top < next.bottom &&
						next.top < item.bottom
					)
				),
				inside: items.every((item) =>
					item.left >= bounds.left - 1 && item.right <= bounds.right + 1 &&
					item.top >= bounds.top - 1 && item.bottom <= bounds.bottom + 1
				),
				overflows: nav.scrollWidth > nav.clientWidth + 1 ||
					document.documentElement.scrollWidth > innerWidth + 1,
				besideTitle: bounds.left > title.right && bounds.top < title.bottom,
				underTitle: bounds.top >= title.bottom && bounds.bottom < bar.getBoundingClientRect().bottom,
				top: bounds.top,
			};
		});
	type Placed = Awaited<ReturnType<typeof placed>>;
	const whole = (at: Placed) => at?.count === 5 && at.rows === 1 && !at.overlaps && at.inside && !at.overflows;
	const wide = await placed();
	if (!whole(wide) || !wide?.besideTitle) {
		fail(`the panes do not stand beside the Operations title: ${JSON.stringify(wide)}`);
	}
	// The sidebar narrows the header a frame at a time, past every width between.
	await tab.setViewportSize({ width: 834, height: 800 });
	await tab.locator('#roomsRailToggle[data-size="normal"]').waitFor();
	for (const move of ["first", "second"]) {
		const heights = await tab.evaluate(async () => {
			const seen = new Set<number>();
			const toggle = document.querySelector<HTMLElement>("#roomsRailToggle")!;
			const was = toggle.getAttribute("aria-expanded");
			toggle.click();
			for (const start = performance.now(); performance.now() - start < 600;) {
				await new Promise(requestAnimationFrame);
				seen.add(Math.round(document.querySelector(".topbar")!.getBoundingClientRect().height));
			}
			const now = document.querySelector("#roomsRailToggle")?.getAttribute("aria-expanded");
			return { moved: now !== was, seen: [...seen] };
		});
		if (!heights.moved || heights.seen.length !== 1) {
			fail(`the header changed height on the sidebar's ${move} move: ${JSON.stringify(heights)}`);
		}
	}

	await tab.setViewportSize({ width: 390, height: 844 });
	const phone = await placed();
	if (!whole(phone) || !phone?.underTitle) {
		fail(`a phone's panes do not stand in one row of the header: ${JSON.stringify(phone)}`);
	}

	// The panes hold their place while the page scrolls under them, and the one
	// chosen from there opens at its own top.
	await tab.click("#listenersOpsLink");
	await tab.waitForSelector("#listenersList");
	const scrolled = await tab.locator("#opsPage").evaluate((page) => {
		page.scrollTop = 200;
		return page.scrollTop;
	});
	if (scrolled !== 200) fail(`the listeners pane did not scroll: ${scrolled}`);
	if ((await placed())?.top !== phone.top) fail("the panes moved when the page scrolled");
	await tab.click("#operatorOpsLink");
	await tab.waitForSelector("#operatorWorkBudgets");
	if (await tab.locator("#opsPage").evaluate((page) => page.scrollTop) !== 0) {
		fail("a pane opened scrolled to where the last one was left");
	}
	await tab.setViewportSize({ width: 760, height: 800 });

	await proveOperationsKeepsTypedFields(tab);

	await tab.click("#operatorOpsLink");
	await tab.waitForFunction(() => location.pathname === "/ops/operator");
	await tab.waitForFunction(
		() => document.getElementById("operatorOpsLink")?.getAttribute("aria-current") === "page",
	).catch(() => fail("the selected operations address is not named as the current page"));
	// A page holding diagnostics beside operator still sees the directory's
	// work budgets, which the operator's own lists do not carry.
	await tab.waitForSelector("#operatorWorkBudgets")
		.catch(() => fail("the operator page with diagnostics held shows no Work budgets section"));

	// A page under the pane has an address of its own. The door opens it, its
	// head and the browser's Back both return, and it loads cold.
	const under = "/ops/operator/deployment";
	const arrived = (path: string, shown: string) =>
		tab.waitForFunction(
			([at, id]) => location.pathname === at && document.querySelector(id) !== null,
			[path, shown] as const,
		).catch(async () => fail(`${path} did not show ${shown}: ${await tab.evaluate(() => location.href)}`));
	await tab.locator("#deploymentOpsDoor .tag", { hasText: deployment.noReport }).waitFor()
		.catch(() => fail("the way to Deployment does not say this host has no report"));
	await tab.focus("#deploymentOpsDoor");
	await tab.keyboard.press("Enter");
	await arrived(under, "#opsBack");
	if (await tab.evaluate(() => document.activeElement?.textContent) !== opsPageDeployment) {
		fail("opening Deployment from the keyboard left focus nowhere");
	}
	if (await tab.getAttribute("#operatorOpsLink", "aria-current") !== "true") {
		fail("Operator is not marked as the section Deployment stands in");
	}
	if (await tab.locator("#operatorWorkBudgets").count() > 0) {
		fail("Deployment opened under the Operator page's lists");
	}
	await tab.click("#opsBack");
	await arrived("/ops/operator", "#deploymentOpsDoor");
	await tab.goBack();
	await arrived(under, "#opsBack");
	await tab.click("#operatorOpsLink");
	await arrived("/ops/operator", "#deploymentOpsDoor");
	await tab.goto(new URL(under, tab.url()).href);
	await arrived(under, "#opsBack");

	// The capability's own word still answers, so a bookmark from before the
	// directory pane lands on the pane that draws it.
	await tab.goto(new URL("/ops/operator", tab.url()).href);
	await tab.waitForFunction(() => location.pathname === "/ops/operator")
		.catch(() => fail("an operator bookmark did not land on the directory pane"));

	// Without the operator link, diagnostics still reads the deployment. The tag
	// is the directory's answer, since a refused read says none.
	await tab.setViewportSize({ width: 1280, height: 800 });
	const openHoldings = async () => {
		await tab.locator('#settingsBtn[data-size="normal"]').click();
		await tab.waitForSelector("#settingsTitle");
		await tab.click("#holdingsTab");
	};
	await openHoldings();
	await tab.click("#opsOperatorToggle");
	await saveCapabilitySet(tab);
	await tab.click("#settingsClose");
	await tab.locator("#deploymentOpsDoor .tag", { hasText: deployment.noReport }).waitFor()
		.catch(() => fail("a diagnostics link does not read how the deployment stands"));
	await tab.click("#deploymentOpsDoor");
	await arrived(under, "#opsBack");
	await tab.getByText(deployment.empty).waitFor()
		.catch(() => fail("a diagnostics link does not open the Deployment page"));

	// Finish with no deployment authority retained in this browser.
	await openHoldings();
	for (const [toggle] of capabilities) {
		if (toggle === "#opsOperatorToggle") continue;
		await tab.click(toggle);
		await tab.waitForFunction(
			(id) => document.querySelector(id)?.getAttribute("aria-checked") === "false",
			toggle,
		).catch(() => fail(`${toggle} did not release its capability`));
	}
	await saveCapabilitySet(tab);
	if ((await savedCapabilityNames(tab)).length !== 0) {
		fail("dropping the capability set left saved authority selections");
	}
	await tab.waitForSelector("#opsBtn", { state: "detached" });
	await tab.click("#settingsClose");
}
