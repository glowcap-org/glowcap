// Posting files, and changing them afterwards.
//
// The second tab is where the proof lands, because it holds none of the bytes:
// anything it draws it fetched over its own session by calling the capability
// the room handed it. Changing a posted line's files is the same claim one step
// on, the room re-broadcasts, and the tab that never had the bytes redraws.

import type { Page } from "playwright";
import { Buffer } from "node:buffer";
import { fileLoading } from "../../lib/text/page.ts";
import { fail } from "../support/fail.ts";
import { runChange } from "./files_change.ts";
import { openLineMenu } from "./harness.ts";
import { bigPng, png } from "./png.ts";
export async function run(
	tab: Page,
	second: Page,
): Promise<(where: string) => Promise<void>> {
	// ── Posting a file ───────────────────────────────────────────────────
	// A real picture through the real path: the picker takes a file, the page
	// uploads it to the room a chunk at a time, and the room broadcasts a line
	// carrying a capability to the copy it holds. The *second* peer is
	// where the proof lands, because that tab has none of the bytes, anything
	// it draws it fetched over its own session by calling that capability.
	if (!(await tab.isDisabled("#sendBtn"))) fail("an empty composer presented Send as ready");
	await tab.setInputFiles("#filePick", {
		name: "dot.png",
		mimeType: "image/png",
		buffer: Buffer.from(png),
	});
	await tab.waitForSelector('.composer-file:has-text("dot.png")', { timeout: 10_000 })
		.catch(() => fail("the selected picture was not attached to the composer"));
	if (await tab.isDisabled("#sendBtn")) fail("attaching a picture did not make Send ready");
	const composerRows = await tab.evaluate(() => {
		const chip = document.querySelector(".composer-file")?.getBoundingClientRect();
		const text = document.querySelector("#line")?.getBoundingClientRect();
		const attach = document.querySelector("#attachBtn")?.getBoundingClientRect();
		const send = document.querySelector("#sendBtn")?.getBoundingClientRect();
		return chip && text && attach && send
			? {
				filesAboveText: chip.bottom <= text.top,
				actionsBelowText: attach.top >= text.bottom && send.top >= text.bottom,
				leftAndRightActions: attach.left < send.left,
			}
			: null;
	});
	if (
		composerRows === null || !composerRows.filesAboveText || !composerRows.actionsBelowText ||
		!composerRows.leftAndRightActions
	) {
		fail(`the composer did not keep file, text, and action rows distinct: ${JSON.stringify(composerRows)}`);
	}
	const premature = await second.$(".bubble .attach-image");
	if (premature !== null) fail("selecting a picture posted it before Send");
	await tab.click("#sendBtn");

	// The second tab draws it: an image element inside a bubble, whose source is
	// a blob URL it minted from bytes it read out of the room.
	await second.waitForFunction(
		() => {
			const img = document.querySelector(".bubble .attach-image img") as HTMLImageElement | null;
			return img !== null && img.src.startsWith("blob:") && img.naturalWidth > 0;
		},
		undefined,
		{ timeout: 30_000 },
	).catch(async () => {
		const describe = (page: Page) => page.locator("#log").innerText().catch(() => "log unavailable");
		fail(
			`the second peer never drew the posted image from the room's blob; sender=${
				JSON.stringify(await describe(tab))
			}; receiver=${JSON.stringify(await describe(second))}`,
		);
	});

	// The box was drawn at the picture's own shape, from dimensions the sender
	// measured and the room relayed. That is what stops a log of images from
	// shoving every line below it down the page as each one loads, and it is
	// invisible unless something asserts it.
	const declaredShape = await second.evaluate(() =>
		(document.querySelector(".bubble .attach-image") as HTMLElement | null)?.style.aspectRatio ?? ""
	);
	if (!/^4\s*\/\s*2$/.test(declaredShape)) {
		fail(`the picture's box reserved ${JSON.stringify(declaredShape)}, not its declared 4/2 shape`);
	}

	// Clicking a picture opens it rather than saving it. The viewer covers the
	// whole interface. It is not a panel inside the conversation column, and
	// Escape leaves it, through the same chain that dismisses Settings.
	// Hold the stage without layout to exercise the cached image's mount before
	// showModal gives it dimensions. A zero-sized box is not a fitted size.
	const hiddenStage = await second.addStyleTag({
		content: ".viewer-stage.viewer-image { display: none !important; }",
	});
	await second.click(".bubble .attach-image");
	await second.waitForFunction(() =>
		document.querySelector<HTMLImageElement>("dialog.viewer:modal img")?.naturalWidth === 4
	);
	if (!await second.locator("#viewerZoom").isDisabled()) {
		fail("an image without a laid-out stage offered actual size");
	}
	await hiddenStage.evaluate((style) => (style as ChildNode).remove());
	await second.waitForSelector(".viewer img", { timeout: 10_000 })
		.catch(() => fail("clicking the picture did not open it"));
	const covers = await second.evaluate(() => {
		const viewer = document.querySelector("dialog.viewer")!;
		const box = viewer.getBoundingClientRect();
		return viewer.matches(":modal") && document.activeElement?.getAttribute("aria-label") === "Close" &&
			box.width >= innerWidth - 1 && box.height >= innerHeight - 1 && box.top <= 1 && box.left <= 1;
	});
	if (!covers) fail("the viewer was not the focused native modal covering the interface");
	// A picture has two sizes: fitted, and actual. The tiny gallery pictures
	// land at their own size when fitted, so actual size would show nothing
	// more, and the bar's zoom button says so by being disabled.
	if (!await second.locator("#viewerZoom").isDisabled()) {
		fail("a picture already at its own size offered actual size");
	}
	await second.keyboard.press("Escape");
	await second.waitForSelector(".viewer", { state: "detached", timeout: 10_000 })
		.catch(() => fail("Escape did not close the picture"));
	await second.waitForFunction(() => document.activeElement?.matches(".attach-image") === true)
		.catch(() => fail("closing the viewer did not return focus to its image"));

	// A picture larger than the stage: fitted shows all of it inside the
	// stage (and the window), smaller than life, and the zoom button (or
	// clicking the picture) switches to actual size, where the stage scrolls
	// natively. Posted here and withdrawn below, so the gallery walks earlier
	// and later see the conversation unchanged.
	await tab.setInputFiles("#filePick", {
		name: "big.png",
		mimeType: "image/png",
		buffer: Buffer.from(bigPng(2200, 1400)),
	});
	await tab.waitForSelector('.composer-file:has-text("big.png")', { timeout: 10_000 })
		.catch(() => fail("the large picture was not attached to the composer"));
	await tab.click("#sendBtn");
	await second.waitForSelector('[aria-label="View big.png"]', { timeout: 30_000 })
		.catch(() => fail("the large picture never reached the other peer"));
	await second.click('[aria-label="View big.png"]');
	await second.waitForSelector('.viewer[aria-label="big.png"] img', { timeout: 30_000 });
	await second.waitForFunction(
		() => {
			const stage = document.querySelector(".viewer-stage.viewer-image");
			const pic = stage?.querySelector("img");
			if (stage == null || pic == null || pic.naturalWidth !== 2200) return false;
			if (pic.clientWidth >= pic.naturalWidth) return false;
			const box = stage.getBoundingClientRect();
			const shown = pic.getBoundingClientRect();
			const slack = 1;
			return shown.left >= box.left - slack && shown.right <= box.right + slack &&
				shown.top >= box.top - slack && shown.bottom <= box.bottom + slack &&
				shown.left >= -slack && shown.top >= -slack &&
				shown.right <= innerWidth + slack && shown.bottom <= innerHeight + slack;
		},
		undefined,
		{ timeout: 10_000 },
	).catch(() => fail("a large picture did not open fitted inside the stage"));
	// The stage measures the picture after layout, through its load event or
	// a resize observation, so the button can enable a frame after the fitted
	// picture appears.
	await second.waitForFunction(
		() => document.querySelector<HTMLButtonElement>("#viewerZoom")?.disabled === false,
		undefined,
		{ timeout: 10_000 },
	).catch(() => fail("a picture larger than the stage did not offer actual size"));
	// Clicking the fitted picture is one handle on the toggle; the bar's
	// button, pressed further down, is the other. Forced, because Playwright's
	// stability heuristic refuses a picture this large while the dialog's open
	// transition settles; the assertions below are what prove the press landed.
	await second.click(".viewer-stage.viewer-image img", { position: { x: 12, y: 12 }, force: true });
	await second.waitForSelector(".viewer-stage.is-actual", { timeout: 10_000 })
		.catch(() => fail("clicking the fitted picture did not put the stage at actual size"));
	const sized = await second.evaluate(() => {
		const box = document.querySelector(".viewer-stage.is-actual");
		const pic = box?.querySelector("img");
		if (box == null || pic == null) return null;
		const centered = box.scrollLeft;
		box.scrollLeft = 40;
		return {
			actual: pic.clientWidth === pic.naturalWidth,
			scrollable: box.scrollWidth > box.clientWidth,
			scrolled: box.scrollLeft !== centered,
		};
	});
	if (sized == null) fail("clicking the fitted picture did not put the stage at actual size");
	// The bar crosses the column the stage draws its scrollbar in, and it cannot
	// answer that by refusing the pointer: what lies under it reads a click as
	// one on the backdrop and closes the viewer. So it stops short by whatever
	// that scrollbar takes. The two links are checked apart, because this
	// browser's scrollbars float over the content and take nothing: the stage
	// reports what it measures, and the bar moves when the report is not zero.
	const gutter = await second.evaluate(() => {
		const stage = document.querySelector(".viewer-stage.is-actual") as HTMLElement | null;
		const dialog = document.querySelector("dialog.viewer") as HTMLElement | null;
		const bar = document.querySelector(".viewer-bar") as HTMLElement | null;
		if (stage == null || dialog == null || bar == null) return null;
		const inset = () => Math.round(innerWidth - bar.getBoundingClientRect().right);
		const reported = dialog.style.getPropertyValue("--viewer-gutter");
		const resting = inset();
		dialog.style.setProperty("--viewer-gutter", "15px");
		const widened = inset();
		dialog.style.setProperty("--viewer-gutter", reported);
		return { measured: stage.offsetWidth - stage.clientWidth, reported, resting, widened };
	});
	if (gutter == null) fail("the viewer bar and its stage were not both on screen at actual size");
	if (gutter.reported !== `${gutter.measured}px`) {
		fail(`the stage did not report the width its scrollbar takes: ${JSON.stringify(gutter)}`);
	}
	if (gutter.resting !== gutter.measured || gutter.widened !== 15) {
		fail(`the viewer bar did not stop short of the stage's scrollbar: ${JSON.stringify(gutter)}`);
	}
	if (!sized.actual) fail("actual size is not one file pixel per CSS pixel");
	if (!sized.scrollable) fail("a picture past the stage does not scroll");
	if (!sized.scrolled) fail("the stage at actual size refused a native scroll");
	await second.click("#viewerZoom");
	await second.waitForFunction(() => document.querySelector(".viewer-stage.is-actual") == null)
		.catch(() => fail("the zoom button did not fit the picture back"));
	// The stage around the picture still leaves, fitted or not.
	await second.click(".viewer-stage.viewer-image", { position: { x: 10, y: 300 } });
	await second.waitForSelector(".viewer", { state: "detached", timeout: 10_000 })
		.catch(() => fail("clicking the stage around the picture did not leave"));
	await tab.fill("#line", "/delete");
	await tab.press("#line", "Enter");
	await second.waitForSelector(".bubble.withdrawn", { timeout: 30_000 })
		.catch(() => fail("withdrawing the large picture never reached the other peer"));
	await proveSvg(tab, second);

	return await runChange(tab, second);
}

/** A script an SVG carries, which nothing on the page may run. */
const SCRIPTED_SVG = '<svg xmlns="http://www.w3.org/2000/svg" width="4096" height="2048" ' +
	'onload="window.svgRan = true"><script>window.svgRan = true</script>' +
	'<rect width="4096" height="2048" fill="#3c7775"/></svg>';

/** An SVG is met as a PNG is: the peer without its bytes draws a picture at
 * the shape it declares, from a PNG drawn from it, and runs nothing it
 * carries. One that draws nothing is a file to save. Both are withdrawn, so
 * the change proof after this sees the conversation as it was. */
async function proveSvg(tab: Page, second: Page) {
	const observed = await second.evaluateHandle(() => {
		const original = URL.createObjectURL;
		const encode = OffscreenCanvas.prototype.convertToBlob;
		const held = Promise.withResolvers<void>();
		OffscreenCanvas.prototype.convertToBlob = async function (options) {
			await held.promise;
			return encode.call(this, options);
		};
		const types = new Map<string, string>();
		URL.createObjectURL = (blob) => {
			const url = original.call(URL, blob);
			if (blob instanceof Blob) types.set(url, blob.type);
			return url;
		};
		return {
			types,
			release: held.resolve,
			restore: () => {
				held.resolve();
				URL.createObjectURL = original;
				OffscreenCanvas.prototype.convertToBlob = encode;
			},
		};
	});
	try {
		const withdraw = async (name: string) => {
			const attachment = `:is([aria-label="View ${name}"], .attach-file .name:text-is("${name}"))`;
			const posted = tab.locator(`.bubble:not(.sending):has(${attachment})`);
			const received = second.locator(`.bubble:has(${attachment})`);
			await received.waitFor();
			await openLineMenu(posted);
			await tab.getByRole("menuitem", { name: "Withdraw", exact: true }).click();
			await received.waitFor({ state: "detached" })
				.catch(() => fail(`withdrawing ${name} never reached the other peer`));
		};
		await tab.setInputFiles("#filePick", {
			name: "mark.svg",
			mimeType: "image/svg+xml",
			buffer: Buffer.from(SCRIPTED_SVG),
		});
		await tab.waitForSelector('.composer-file:has-text("mark.svg")', { timeout: 10_000 })
			.catch(() => fail("the SVG was not attached to the composer"));
		await tab.click("#sendBtn");
		// The preview is held, so the picture is still drawing and its button
		// is named by that wait.
		await second.getByRole("button", { name: fileLoading("mark.svg") }).click();
		const [download] = await Promise.all([
			second.waitForEvent("download"),
			second.getByRole("button", { name: "Download mark.svg" }).click(),
		]);
		const saved = await download.path();
		const mime = await observed.evaluate(({ types }, url) => types.get(url), download.url());
		if (mime !== "application/octet-stream") fail(`the original SVG download was exposed as ${mime}`);
		if (
			saved == null || download.suggestedFilename() !== "mark.svg" ||
			await Deno.readTextFile(saved) !== SCRIPTED_SVG
		) {
			fail("saving an SVG changed its original file");
		}
		await observed.evaluate(({ release }) => release());
		await second.waitForFunction(
			() => {
				const img = document.querySelector<HTMLImageElement>('[aria-label="View mark.svg"] img');
				return img != null && img.naturalWidth === 2048 && img.naturalHeight === 1024;
			},
			undefined,
			{ timeout: 30_000 },
		).catch(() => fail("the other peer never drew the SVG at its declared size"));
		const drawn = await observed.evaluate(({ types }) => ({
			shape: document.querySelector<HTMLElement>('[aria-label="View mark.svg"]')?.style.aspectRatio ?? "",
			ran: "svgRan" in globalThis,
			type: types.get(document.querySelector<HTMLImageElement>('[aria-label="View mark.svg"] img')?.src ?? ""),
		}));
		if (!/^4096\s*\/\s*2048$/.test(drawn.shape)) {
			fail(`the SVG's box reserved ${JSON.stringify(drawn.shape)}, not 4096/2048`);
		}
		if (drawn.ran || await tab.evaluate(() => "svgRan" in globalThis)) fail("a page ran the script an SVG carried");
		if (drawn.type !== "image/png") fail("the preview did not hold PNG bytes");
		const viewerImage = second.locator(".viewer-stage img");
		await viewerImage.waitFor();
		const fitted = await viewerImage.boundingBox();
		const viewport = second.viewportSize();
		if (
			fitted == null || viewport == null || fitted.width > viewport.width ||
			Math.abs(fitted.width / fitted.height - 2) > 0.01
		) {
			fail("the fitted SVG did not match the stage and its declared aspect ratio");
		}
		await second.locator("#viewerZoom").click();
		const actualImage = second.locator(".viewer-stage.is-actual img");
		await actualImage.waitFor();
		const actual = await actualImage.evaluate((image) => ({
			width: image.clientWidth,
			height: image.clientHeight,
		}));
		if (actual.width !== 4096 || actual.height !== 2048) {
			fail(`Actual Size showed ${actual.width} × ${actual.height} instead of 4096 × 2048`);
		}

		await second.keyboard.press("Escape");
		await second.locator(".viewer").waitFor({ state: "detached" });
		await second.locator('[aria-label="View mark.svg"]:focus').waitFor();
		await withdraw("mark.svg");

		await tab.setInputFiles("#filePick", {
			name: "broken.svg",
			mimeType: "image/svg+xml",
			buffer: Buffer.from("<svg"),
		});
		await tab.waitForSelector('.composer-file:has-text("broken.svg")', { timeout: 10_000 })
			.catch(() => fail("the broken SVG was not attached to the composer"));
		await tab.click("#sendBtn");
		await second.waitForSelector('.attach-file:has-text("broken.svg")', { timeout: 30_000 })
			.catch(() => fail("an SVG that draws nothing was not offered as a file to save"));
		await withdraw("broken.svg");

		// Two maximum raster previews cannot both fit. The open one stays,
		// and stepping to the other can reclaim the one we leave.
		const postSquare = async (name: string, color: string) => {
			await tab.setInputFiles("#filePick", {
				name,
				mimeType: "image/svg+xml",
				buffer: Buffer.from(
					'<svg xmlns="http://www.w3.org/2000/svg" width="2048" height="2048">' +
						`<rect width="2048" height="2048" fill="${color}"/></svg>`,
				),
			});
			await tab.locator(".composer-file").filter({ hasText: name }).waitFor();
			await tab.click("#sendBtn");
		};
		const drawnSquare = (name: string) => second.locator(`dialog.viewer[aria-label="${name}"] img`);
		await postSquare("square-a.svg", "red");
		await second.getByRole("button", { name: "View square-a.svg" }).click();
		await drawnSquare("square-a.svg").waitFor();
		await postSquare("square-b.svg", "blue");
		await second.locator('.attach-file:has-text("square-b.svg")').waitFor();
		await drawnSquare("square-a.svg").waitFor();
		await second.keyboard.press("ArrowRight");
		await drawnSquare("square-b.svg").waitFor();
		await second.locator('.attach-file:has-text("square-a.svg")').waitFor();
		await second.keyboard.press("ArrowLeft");
		await drawnSquare("square-a.svg").waitFor();
		await second.keyboard.press("Escape");
		await second.locator(".viewer").waitFor({ state: "detached" });
		await second.getByRole("button", { name: "Show square-b.svg" }).click();
		await drawnSquare("square-b.svg").waitFor();
		await second.keyboard.press("Escape");
		await second.locator(".viewer").waitFor({ state: "detached" });
		await second.locator('[aria-label="View square-b.svg"]:focus').waitFor();
		await withdraw("square-b.svg");
		await withdraw("square-a.svg");
	} finally {
		await observed.evaluate(({ restore }) => restore());
		await observed.dispose();
	}
}
