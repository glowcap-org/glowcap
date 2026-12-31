// A sign-in proxy protects the page, directory lookup, and link-preview reads,
// and a page hosted elsewhere reads through it once the browser has signed in.
import type { Browser } from "playwright";
import { fail } from "../support/fail.ts";
import { establishLocalSession } from "../support/session_setup.ts";
import { serverHidden, serverOpen } from "../../lib/text/server_trouble.ts";
import { serverTestAnswers } from "../../lib/text/server_choice.ts";

export async function proveProxySignIn(browser: Browser, httpPort: number): Promise<void> {
	const context = await browser.newContext();
	try {
		const page = await context.newPage();
		const base = `http://127.0.0.1:${httpPort}/`;
		const signIn = new URL("sign-in", base);
		const cookie = "rooms_test_login=confirmed";
		let readLocator = false;
		let readPreview = false;
		const target = "https://signed-in.example/article";
		await context.route(`${base}**`, async (route) => {
			const request = route.request();
			if (request.url() === signIn.href) {
				return route.fulfill({ body: "Signed in", headers: { "set-cookie": `${cookie}; Path=/; HttpOnly` } });
			}
			const sent = (await request.allHeaders()).cookie?.split("; ").includes(cookie);
			if (!sent) {
				return route.fulfill({ status: 401, contentType: "text/html", body: '<a href="/sign-in">Sign in</a>' });
			}
			const address = new URL(request.url());
			if (address.pathname === "/locator") readLocator = true;
			if (address.pathname === "/link-preview" && address.searchParams.get("url") === target) {
				readPreview = true;
				return route.fulfill({
					contentType: "application/json",
					body: JSON.stringify({
						ok: true,
						metadata: { requestedUrl: target, title: "Signed-in preview", images: [] },
					}),
				});
			}
			return route.continue();
		});
		const anonymous = await page.goto(base);
		if (anonymous?.status() !== 401) fail("the protected Rooms page skipped sign-in");
		await page.getByRole("link", { name: "Sign in" }).click();
		await page.waitForURL(signIn.href);
		await page.goto(base);
		await establishLocalSession(page);
		await page.fill("#nick", "signed-in");
		await page.fill("#room", "signed-in-room");
		await page.click("#joinBtn");
		await page.waitForSelector("#line:not([disabled])", { timeout: 30_000 });
		if (!readLocator) fail("the Rooms page never read its directory with the browser login");
		await page.fill("#line", target);
		await page.locator(".draft-link-previews .link-preview-card.ready").waitFor({ timeout: 10_000 });
		if (!readPreview) fail("the Rooms page never read its preview with the browser login");
	} finally {
		await context.close();
	}
}

/** The published page, whose origin a server lists by default, tests a server
 * behind a login gateway. The gateway is a real HTTP server, because a reply
 * Playwright makes up lists the page on its own and its redirect leads out to
 * the network. */
export async function proveSignInFromAnotherPage(browser: Browser, httpPort: number): Promise<void> {
	const front = `http://127.0.0.1:${httpPort}`;
	const hosted = "https://glowcap.org";
	const cookie = "rooms_test_login=confirmed";
	let cookiesSent = 0;
	const gateway = Deno.serve({ hostname: "127.0.0.1", port: 0, onListen() {} }, (request) => {
		const { pathname, search } = new URL(request.url);
		if (request.headers.get("sec-fetch-mode") === "navigate") {
			return new Response("Signed in", {
				headers: { "set-cookie": `${cookie}; Path=/; Secure; HttpOnly; SameSite=None` },
			});
		}
		if (pathname === "/login") return new Response("Sign in");
		if (!request.headers.get("cookie")?.split("; ").includes(cookie)) {
			return new Response(null, { status: 302, headers: { location: "/login" } });
		}
		cookiesSent += 1;
		return fetch(`${front}${pathname}${search}`, { headers: { origin: request.headers.get("origin") ?? "" } });
	});
	const server = `http://localhost:${gateway.addr.port}/`;
	const context = await browser.newContext();
	try {
		await context.grantPermissions(["local-network-access"], { origin: hosted });
		await context.route(`${hosted}/**`, async (route) => {
			const { pathname, search } = new URL(route.request().url());
			const response = await route.fetch({ url: `${front}${pathname}${search}` });
			if (route.request().resourceType() !== "document") return route.fulfill({ response });
			const body = (await response.text()).replace("<head>", '<head><meta name="rooms-host" content="static" />');
			await route.fulfill({ response, body });
		});
		const page = await context.newPage();
		await page.goto(`${hosted}/`);
		await page.click("#sessionServerChange", { timeout: 60_000 });
		await page.fill("#serverAddress", server);
		await page.click("#serverTest");
		const said = page.locator("#serverTestSaid");
		await said.getByText(serverHidden(hosted).said).waitFor({ timeout: 15_000 })
			.catch(async () => fail(`a server behind a login was not named as one: ${await said.textContent()}`));
		const [signedIn] = await Promise.all([
			context.waitForEvent("page"),
			page.getByRole("link", { name: serverOpen }).click(),
		]);
		await signedIn.getByText("Signed in").waitFor({ timeout: 15_000 });
		await page.click("#serverTest");
		await said.getByText(serverTestAnswers).waitFor({ timeout: 15_000 })
			.catch(async () => fail(`a signed-in browser could not read its server: ${await said.textContent()}`));
		if (cookiesSent === 0) fail("the server answered without the browser login");
	} finally {
		await context.close();
		await gateway.shutdown();
	}
}
