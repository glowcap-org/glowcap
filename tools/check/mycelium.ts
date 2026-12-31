// zig build mycelium-test passes the browser bundle as argv[0] and runs from
// the repository root. Count GPU work and prove activity stops at its boundary.
// SwiftShader timings are not measurements of a phone.
import { type Browser, chromium, type Page } from "playwright";
import { deepStrictEqual as assertEquals, ok as assert } from "node:assert/strict";
import type {} from "./mycelium_page.ts";

const bundle = await Deno.readFile(Deno.args[0]);
const tokens = await Deno.readFile("ui/tokens.css");
const server = Deno.serve({ hostname: "127.0.0.1", port: 0, onListen() {} }, (request) => {
	const path = new URL(request.url).pathname;
	if (path === "/fixture.js") return new Response(bundle, { headers: { "content-type": "text/javascript" } });
	if (path === "/tokens.css") return new Response(tokens, { headers: { "content-type": "text/css" } });
	if (path !== "/") return new Response(null, { status: 404 });
	return new Response(
		'<meta name="viewport" content="width=device-width, initial-scale=1">' +
			'<link rel="stylesheet" href="/tokens.css"><body><script type="module" src="/fixture.js"></script></body>',
		{ headers: { "content-type": "text/html" } },
	);
});
let browser: Awaited<ReturnType<typeof chromium.launch>> | undefined;
try {
	browser = await chromium.launch({
		channel: "chromium",
		headless: true,
		args: [
			"--no-sandbox",
			"--enable-unsafe-webgpu",
			"--enable-unsafe-swiftshader",
			"--use-webgpu-adapter=swiftshader",
		],
	});
	await drift(browser);
	for (const mobile of [true, false]) {
		const page = await browser.newPage({
			viewport: mobile ? { width: 390, height: 844 } : { width: 1280, height: 800 },
			deviceScaleFactor: mobile ? 3 : 1,
			isMobile: mobile,
			hasTouch: mobile,
		});
		const errors: string[] = [];
		page.on("pageerror", (error) => errors.push(error.message));
		try {
			await freeze(page);
			await page.goto(`http://127.0.0.1:${server.addr.port}/`);
			const mounted = await page.evaluate(() => myceliumFixture.start());
			assertEquals(mounted, !mobile);
			if (mobile) {
				await page.mouse.click(10, 10);
				await page.setViewportSize({ width: 844, height: 390 });
				await page.evaluate(() => document.documentElement.setAttribute("data-theme", "dark"));
				await page.clock.fastForward(10_000);
				const cost = await page.evaluate(() => myceliumFixture.read());
				assert(Object.values(cost).every((value) => value === 0), JSON.stringify(cost));
				console.log("mycelium mobile:", JSON.stringify(cost));
				continue;
			}
			await page.clock.fastForward(850);
			const grown = await page.evaluate(() => myceliumFixture.read());
			assertEquals(grown.canvases, 3);
			assertEquals(
				await page.evaluate(() => myceliumFixture.rises()),
				{ far: null, focal: 0, near: 0, light: 0, boxes: 3 },
				"a page that does not drift keeps the far plane on the focal canvas and moves nothing",
			);
			assert(grown.buffers > 0 && grown.pipelines > 0 && grown.submissions > 0);
			await page.clock.fastForward(100);
			assertEquals(
				(await page.evaluate(() => myceliumFixture.read())).planes,
				grown.planes,
				"cooling must not redraw geometry",
			);
			// The light's frames wait for the device: a run of display frames
			// with no time for the device to finish between them draws one.
			await page.evaluate(() => myceliumFixture.settled());
			const ready = (await page.evaluate(() => myceliumFixture.read())).submissions;
			await page.clock.runFor(64);
			assertEquals(
				(await page.evaluate(() => myceliumFixture.read())).submissions,
				ready + 1,
				"a frame waits for the device to finish the last",
			);
			await page.evaluate(() => myceliumFixture.settled());
			await page.evaluate(() => document.documentElement.setAttribute("data-theme", "dark"));
			await page.clock.fastForward(100);
			assert(
				(await page.evaluate(() => myceliumFixture.read())).planes > grown.planes,
				"theme changes must repaint during cooling",
			);

			await page.evaluate(() => myceliumFixture.hide(true));
			const hidden = await page.evaluate(() => myceliumFixture.read());
			assertEquals(hidden.timers, 0);
			assertEquals(hidden.frames, 0);
			await page.clock.fastForward(10_000);
			assertEquals(await page.evaluate(() => myceliumFixture.read()), hidden);
			await page.evaluate(() => myceliumFixture.hide(false));
			const visible = await page.evaluate(() => myceliumFixture.read());
			assertEquals(visible.timers, 2, "one ambient timer and one breath timer after resume");
			await page.evaluate(() => myceliumFixture.hide(false));
			assertEquals(
				(await page.evaluate(() => myceliumFixture.read())).timers,
				2,
				"resume cannot duplicate timers",
			);

			// A wave is alight when a dialog opens. It finishes its run, and then
			// the ground holds still.
			await page.mouse.click(40, 40);
			await page.clock.runFor(64);
			await page.evaluate(() => myceliumFixture.settled());
			const waving = (await page.evaluate(() => myceliumFixture.read())).submissions;
			await page.clock.runFor(64);
			assert(
				(await page.evaluate(() => myceliumFixture.read())).submissions > waving,
				"a wave draws while no dialog covers the ground",
			);
			// Each depth stands where a breath would have it partway through
			// its swell, and its fade starts from there.
			const began = await page.evaluate(async () => {
				const canvases = [...document.querySelectorAll<HTMLCanvasElement>("canvas:not(.mycelium-light)")];
				for (const canvas of canvases) canvas.style.opacity = "0.9";
				const dialog = document.createElement("dialog");
				dialog.style.background = "transparent";
				document.body.append(dialog);
				dialog.showModal();
				await Promise.resolve();
				return canvases.map((canvas) =>
					canvas.getAnimations().map((fade) =>
						fade.effect instanceof KeyframeEffect ? fade.effect.getKeyframes()[0]?.opacity : null
					)
				);
			});
			assert(began.length > 0);
			assertEquals(began, began.map(() => ["0.9"]), "each depth eases from where it stood");
			await page.evaluate(() => myceliumFixture.settled());
			const opened = await page.evaluate(() => myceliumFixture.read());
			assertEquals(opened.timers, 0, "no breath or ambient timer runs under a dialog");
			// The breath moved each depth by its style alone. Under a dialog one
			// fade carries each depth from where it stood to rest.
			const depths = await page.evaluate(async () => {
				const canvases = [...document.querySelectorAll("canvas:not(.mycelium-light)")];
				await Promise.all(canvases.flatMap((canvas) => canvas.getAnimations().map((fade) => fade.finished)));
				return canvases.map((canvas) => ({
					fades: canvas.getAnimations().length,
					opacity: getComputedStyle(canvas).opacity,
				}));
			});
			assert(depths.length > 0);
			assertEquals(depths, depths.map(() => ({ fades: 1, opacity: "0.82" })), "each depth eases to rest");
			// Longer than a wave runs and than the mouse's light lingers. A frame
			// that waited for the device draws the light gone on the next tick.
			await page.clock.runFor(2000);
			await page.evaluate(() => myceliumFixture.settled());
			await page.clock.runFor(64);
			await page.evaluate(() => myceliumFixture.settled());
			const covered = await page.evaluate(() => myceliumFixture.read());
			assert(covered.submissions > opened.submissions, "a wave alight when a dialog opens finishes its run");
			assertEquals(covered.frames, 0, "no frame is asked for once that light has run out");
			assertEquals(covered.timers, 0, "the breath stays at rest once its fade ends");
			await page.evaluate(() => {
				const backdrop = document.querySelector("dialog");
				const pointer = { bubbles: true, pointerType: "mouse", clientX: 8, clientY: 8 };
				backdrop?.dispatchEvent(new PointerEvent("pointermove", pointer));
				backdrop?.dispatchEvent(new PointerEvent("pointerdown", pointer));
			});
			await page.clock.runFor(6500);
			assertEquals(
				await page.evaluate(() => myceliumFixture.read()),
				covered,
				"a dialog holds every buffer, plane, timer, frame and submission still",
			);
			// Connections that return behind a dialog brighten the ground, and
			// the threads do not grow in again behind it.
			const returned = await page.evaluate(async () => {
				myceliumFixture.fade();
				myceliumFixture.regrow();
				const canvases = [...document.querySelectorAll("canvas:not(.mycelium-light)")];
				await Promise.all(canvases.flatMap((canvas) => canvas.getAnimations().map((fade) => fade.finished)));
				return canvases.map((canvas) => getComputedStyle(canvas).opacity);
			});
			assertEquals(returned, returned.map(() => "0.82"), "the ground is back to its full light");
			assertEquals((await page.evaluate(() => myceliumFixture.read())).frames, 0);
			await page.evaluate(() => {
				const dialog = document.querySelector("dialog");
				const closed = new Promise((done) => dialog?.addEventListener("close", done, { once: true }));
				dialog?.close();
				return closed;
			});
			await page.evaluate(() => myceliumFixture.settled());
			assertEquals(
				(await page.evaluate(() => myceliumFixture.read())).timers,
				2,
				"a closed dialog resumes one ambient and one breath timer",
			);
			await page.evaluate(() => document.querySelector("dialog")?.remove());
			const open = (await page.evaluate(() => myceliumFixture.read())).submissions;
			await page.mouse.click(40, 40);
			await page.clock.runFor(64);
			assert(
				(await page.evaluate(() => myceliumFixture.read())).submissions > open,
				"a wave draws again once the dialog closes",
			);
			// A dialog removed from the page without close() uncovers the ground
			// too. It goes while the ground is still easing to rest, so the ease
			// runs out and the breath starts from rest when it ends.
			const easing = await page.evaluate(async () => {
				const dialog = document.createElement("dialog");
				document.body.append(dialog);
				dialog.showModal();
				await Promise.resolve();
				dialog.remove();
				await Promise.resolve();
				const canvases = [...document.querySelectorAll("canvas:not(.mycelium-light)")];
				const running = canvases.map((canvas) => canvas.getAnimations().map((fade) => fade.playState));
				await Promise.all(canvases.flatMap((canvas) => canvas.getAnimations().map((fade) => fade.finished)));
				return running;
			});
			assert(easing.length > 0);
			assertEquals(easing, easing.map(() => ["running"]), "a dialog gone at once leaves the ease running");
			assertEquals(
				(await page.evaluate(() => myceliumFixture.read())).timers,
				2,
				"a dialog removed without close() uncovers the ground",
			);
			// The same move over a transparent dialog that is open and not modal
			// reaches the ground, so the stillness above is the cover's and not
			// the dialog element's. The dialog is shown in a step of its own, so
			// the ground has heard of it before the move.
			await page.clock.runFor(1800);
			await page.evaluate(() => myceliumFixture.settled());
			await page.clock.runFor(64);
			assertEquals((await page.evaluate(() => myceliumFixture.read())).frames, 0);
			await page.evaluate(() => {
				const dialog = document.createElement("dialog");
				dialog.style.background = "transparent";
				document.body.append(dialog);
				dialog.show();
			});
			await page.evaluate(() => {
				const dialog = document.querySelector("dialog");
				const pointer = { bubbles: true, pointerType: "mouse", clientX: 8, clientY: 8 };
				dialog?.dispatchEvent(new PointerEvent("pointermove", pointer));
				dialog?.remove();
			});
			assertEquals(
				(await page.evaluate(() => myceliumFixture.read())).frames,
				1,
				"a move over a dialog that is not modal asks for a frame",
			);

			await page.evaluate(() => myceliumFixture.expectMotionChange());
			await page.emulateMedia({ reducedMotion: "reduce" });
			await page.evaluate(() => myceliumFixture.motionChanged());
			const reduced = await page.evaluate(() => myceliumFixture.read());
			assertEquals(reduced.timers, 0);
			assertEquals(reduced.frames, 0);
			await page.clock.fastForward(10_000);
			assertEquals(await page.evaluate(() => myceliumFixture.read()), reduced);
			await page.evaluate(() => myceliumFixture.expectMotionChange());
			await page.emulateMedia({ reducedMotion: "no-preference" });
			await page.evaluate(() => myceliumFixture.motionChanged());
			assertEquals((await page.evaluate(() => myceliumFixture.read())).timers, 2);
			const beforeLoss = await page.evaluate(() => myceliumFixture.read());
			await page.evaluate(() => myceliumFixture.loseDevice());
			const recovered = await page.evaluate(() => myceliumFixture.read());
			assert(recovered.adapters > beforeLoss.adapters && recovered.buffers > beforeLoss.buffers);
			assertEquals(recovered.timers, 2, "device recovery starts one ambient and one breath timer");
			assertEquals(await page.evaluate(() => myceliumFixture.gpuErrors()), []);
			const caught = await page.evaluate(async () => {
				const { planes, frames } = myceliumFixture.read();
				myceliumFixture.fade();
				myceliumFixture.regrow();
				const after = myceliumFixture.read();
				const canvases = [...document.querySelectorAll("canvas")];
				await Promise.all(canvases.flatMap((canvas) => canvas.getAnimations().map((fade) => fade.finished)));
				return { planes: after.planes - planes, frames: after.frames - frames };
			});
			assertEquals(caught, { planes: 0, frames: 0 }, "threads still fading brighten and are not grown again");
			const faded = await page.evaluate(async () => {
				myceliumFixture.fade();
				const canvases = [...document.querySelectorAll("canvas")];
				await Promise.all(canvases.flatMap((canvas) => canvas.getAnimations().map((fade) => fade.finished)));
				return canvases.map((canvas) => getComputedStyle(canvas).opacity);
			});
			assertEquals(faded, faded.map(() => "0"), "the threads and their light are gone");
			const awayAt = await page.evaluate(() => myceliumFixture.read());
			assertEquals(awayAt.timers, 0);
			await page.mouse.move(12, 12);
			await page.mouse.down();
			await page.mouse.up();
			assertEquals((await page.evaluate(() => myceliumFixture.read())).frames, 0, "the pointer lights nothing");
			await page.evaluate(() => myceliumFixture.regrow());
			assertEquals((await page.evaluate(() => myceliumFixture.read())).frames, 1);
			await page.evaluate(() => myceliumFixture.stop());
			const stopped = await page.evaluate(() => myceliumFixture.read());
			assertEquals(stopped.canvases, 0);
			assertEquals(stopped.timers, 0);
			assertEquals(stopped.frames, 0);
			assertEquals(stopped.unconfigured, 3);
			await page.evaluate(() => {
				myceliumFixture.hide(true);
				myceliumFixture.hide(false);
				myceliumFixture.regrow();
			});
			await page.clock.fastForward(10_000);
			assertEquals(await page.evaluate(() => myceliumFixture.read()), stopped);
			console.log("mycelium desktop: growth, theme, suspension, device recovery and teardown passed");
		} finally {
			await page.close();
			assertEquals(errors, []);
		}
	}
} finally {
	await browser?.close();
	await server.shutdown();
}

/** Hold the page's clock still before it loads. An installed clock follows
 * real time until it is paused, and pausing never moves it back, so it starts
 * a minute before the moment it pauses at. The check runs under a one-minute
 * deadline, so no pause can come later than that. */
async function freeze(page: Page) {
	const epoch = Date.parse("2026-01-01T00:00:00Z");
	await page.clock.install({ time: epoch - 60_000 });
	await page.clock.pauseAt(epoch);
}

/** The site's drift: each plane rises by its own share of the scroll, moved
 * by the compositor with nothing redrawn, holds still under reduced motion,
 * and hears no scroll once stopped. */
async function drift(browser: Browser) {
	const page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
	const errors: string[] = [];
	page.on("pageerror", (error) => errors.push(error.message));
	try {
		await freeze(page);
		await page.goto(`http://127.0.0.1:${server.addr.port}/?drift`);
		assertEquals(await page.evaluate(() => myceliumFixture.start()), true);
		await page.clock.fastForward(950);
		const rises = () => page.evaluate(() => myceliumFixture.rises());
		const top = { far: 0, focal: 0, near: 0, light: 0, boxes: 4 };
		const grown = await page.evaluate(() => myceliumFixture.read());
		assertEquals(grown.canvases, 4);
		assertEquals(await rises(), top);
		await page.evaluate(() => myceliumFixture.scroll(document.documentElement.scrollHeight));
		await page.clock.runFor(32);
		const bottom = { far: -28, focal: -64, near: -150, light: -64, boxes: 4 };
		assertEquals(await rises(), bottom);
		assertEquals(
			(await page.evaluate(() => myceliumFixture.read())).planes,
			grown.planes,
			"scrolling redraws nothing",
		);

		await page.evaluate(() => myceliumFixture.expectMotionChange());
		await page.emulateMedia({ reducedMotion: "reduce" });
		await page.evaluate(() => myceliumFixture.motionChanged());
		assertEquals(await rises(), top, "reduced motion holds the ground still");
		await page.evaluate(() => myceliumFixture.expectMotionChange());
		await page.emulateMedia({ reducedMotion: "no-preference" });
		await page.evaluate(() => myceliumFixture.motionChanged());
		assertEquals(await rises(), bottom);

		await page.evaluate(() => myceliumFixture.stop());
		const stopped = await page.evaluate(() => myceliumFixture.read());
		assertEquals(stopped.unconfigured, 4);
		assertEquals((await rises()).boxes, 0);
		await page.evaluate(() => myceliumFixture.scroll(0));
		await page.clock.runFor(32);
		assertEquals(await page.evaluate(() => myceliumFixture.read()), stopped, "a stopped ground hears no scroll");
		console.log("mycelium drift: rise, reduced motion and teardown passed");
	} finally {
		await page.close();
		assertEquals(errors, []);
	}
}
