/**
 * headless.ts: the one place ocapnviz's browser scripts start Chromium and
 * bring the app to its Build stage.
 *
 * Chromium in the devcontainer has neither the kernel support its sandbox
 * helper expects nor a GPU, so `--no-sandbox` skips the sandbox and
 * `--disable-gpu` skips the device probe. Without them the launch fails or
 * stalls before the first page.
 */
import type {} from "../../src/inspection.ts";
import { type Browser, type BrowserContextOptions, chromium, type Page } from "playwright";

/** Start the container's headless Chromium, with `more` after the arguments
 * every launch needs. The caller owns `close()`. */
export function launchHeadless(more: string[] = []): Promise<Browser> {
	return chromium.launch({
		headless: true,
		args: ["--no-sandbox", "--disable-gpu", ...more],
	});
}

/** Open a page on `browser` with the app's saved state cleared, so a run
 *  starts from the app's first-run document. */
export async function openFreshPage(
	browser: Browser,
	contextOptions: BrowserContextOptions,
): Promise<Page> {
	const context = await browser.newContext(contextOptions);
	const page = await context.newPage();
	await page.addInitScript(() => {
		try {
			localStorage.removeItem("ocapnviz:app-state");
		} catch { /* first run has nothing to clear */ }
	});
	return page;
}

/** A page at the Build stage with the first peer the stage draws selected,
 *  which puts the peer panel in the Inspector. */
interface BuildStage {
	browser: Browser;
	page: Page;
	/** Page errors seen so far; a probe appends its own findings. */
	failures: string[];
}

/**
 * Load `url` in a 1600x1000 window, switch to Build mode, and click the
 * first peer. Prints a failure and exits when the stage draws no peer, since
 * every probe built on this needs one.
 */
export async function openBuildStage(url: string): Promise<BuildStage> {
	const browser = await launchHeadless();
	const page = await openFreshPage(browser, {
		viewport: { width: 1600, height: 1000 },
	});
	const failures: string[] = [];
	page.on("pageerror", (e) => failures.push(`pageerror: ${e.message}`));
	await page.goto(url, { waitUntil: "networkidle" });
	await page.waitForSelector("canvas#ocv-pixi");
	await page.waitForTimeout(500);
	await page.getByRole("radio", { name: "Build" }).click();
	await page.waitForTimeout(300);

	const { peers: [first] } = await targets(page);
	if (!first) {
		console.log("FAIL — no peers on stage");
		await browser.close();
		Deno.exit(1);
	}
	await page.mouse.click(first.sx, first.sy);
	await page.waitForTimeout(300);
	return { browser, page, failures };
}

export type Pt = { id: string; sx: number; sy: number };

/** Convert the engine's world coordinates to browser click targets. */
export function targets(page: Page) {
	return page.evaluate(() => {
		const engine = globalThis.__ocv?.engine;
		const vp = globalThis.__ocvViewport;
		const peers: Pt[] = [];
		const sessions: Pt[] = [];
		const ends: Pt[] = [];
		const messages: Pt[] = [];
		if (!engine || !vp) return { peers, sessions, ends, messages };
		const positions = new Map<string, { x: number; y: number }>();
		const point = (id: string, x: number, y: number) => {
			const s = vp.toScreen(x, y);
			return { id, sx: s.x, sy: s.y };
		};
		for (const { peer, position } of engine.queries.peers) {
			if (!position) continue;
			positions.set(peer.id, position);
			peers.push(point(peer.id, position.x, position.y));
		}
		for (const { endpoint, position } of engine.world.with("endpoint", "position")) {
			positions.set(endpoint.id, position);
			ends.push(point(endpoint.id, position.x, position.y));
		}
		for (const { session, endpoints } of engine.queries.sessions) {
			const a = positions.get(endpoints.a);
			const b = positions.get(endpoints.b);
			if (a && b) sessions.push(point(session.id, (a.x + b.x) / 2, (a.y + b.y) / 2));
		}
		for (const { messageInFlight, position } of engine.world.with("messageInFlight", "position")) {
			messages.push(point(messageInFlight.id, position.x, position.y));
		}
		return { peers, sessions, ends, messages };
	});
}

export async function seekTo(page: Page, t: number) {
	await page.evaluate((ms) => {
		const engine = globalThis.__ocv?.engine;
		if (!engine) throw new Error("No visualization engine on this page");
		engine.enqueue({ kind: "seekTo", t: ms });
	}, t);
	await page.waitForTimeout(300);
}

export function selection(page: Page) {
	return page.evaluate(() => [...(globalThis.__ocv?.selection?.selection ?? [])]);
}
