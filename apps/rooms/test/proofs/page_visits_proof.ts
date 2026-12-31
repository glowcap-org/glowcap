import { spawnWeb, webPort } from "../support/web_front.ts";
// Fresh visits to the Rooms page, each in a browser context of its own.
//
// None of them needs the conversation `page_proof.ts` carries from phase to
// phase: how the page opens and says why it cannot, how a reader chooses a
// server, how the message log moves, what a phone can reach, and a sign-in
// proxy in front of it all.
//
//   zig build rooms-web-visits

import { chromium } from "playwright";
import { reapOwned } from "../support/children.ts";
import { ROOT } from "../support/paths.ts";
import { phasesWithin } from "../support/phases.ts";
import { waitForHttp } from "../support/rooms_server.ts";
import * as logTravel from "../scenes/log_travel.ts";
import { proveFocusKeepsMobileViewport } from "../scenes/mobile_controls.ts";
import { proveSessionOpenFailure, proveSlowRuntimeRecovers, proveUnavailablePage } from "../scenes/opening_failures.ts";
import { proveOpeningWithoutMotion } from "../scenes/opening_motion.ts";
import * as phoneCover from "../scenes/phone_cover.ts";
import { proveProxySignIn, proveSignInFromAnotherPage } from "../scenes/proxy_sign_in.ts";
import { proveServerConnection, proveServerOffers } from "../scenes/server_selection.ts";
import { proveSessionOffer } from "../scenes/session_establishment.ts";
import * as settingsForms from "../scenes/settings_forms.ts";
import { proveStaticServerSetup } from "../scenes/static_server_setup.ts";
import * as touchTargets from "../scenes/touch_targets.ts";

const front = spawnWeb({
	// The secure-origin scene opens this front at a network address, so it
	// listens beyond loopback.
	args: ["--transport=tcp", "--http-bind=0.0.0.0", "0"],
	cwd: ROOT,
	stdout: "piped",
	stderr: "inherit",
});
const httpPort = await webPort(front);

let browser: Awaited<ReturnType<typeof chromium.launch>> | null = null;
const { phase, end, finished } = phasesWithin("page-visits", 270, () => browser);
try {
	await waitForHttp(httpPort);
	const visitor = await chromium.launch({ args: ["--no-sandbox"] });
	browser = visitor;
	await phase("reduced motion", () => proveOpeningWithoutMotion(visitor, httpPort));
	await phase("unavailable page", () => proveUnavailablePage(visitor, httpPort));
	await phase("server connection", () => proveServerConnection(visitor, httpPort));
	await phase("session offer", () => proveSessionOffer(visitor, httpPort));
	await phase("static setup", () => proveStaticServerSetup(visitor, httpPort));
	await phase("server offers", () => proveServerOffers(visitor, httpPort));
	await phase("failed open", () => proveSessionOpenFailure(visitor, httpPort));
	await phase("slow runtime", () => proveSlowRuntimeRecovers(visitor, httpPort));
	await phase("settings forms", () => settingsForms.run(visitor, httpPort));
	await phase("mobile focus", () => proveFocusKeepsMobileViewport(visitor, httpPort));
	await phase("log travel", () => logTravel.run(visitor, httpPort));
	await phase("phone cover", () => phoneCover.run(visitor, httpPort));
	await phase("touch targets", () => touchTargets.run(visitor, httpPort));
	await phase("sign-in", () => proveProxySignIn(visitor, httpPort));
	await phase("sign-in elsewhere", () => proveSignInFromAnotherPage(visitor, httpPort));
	console.log(`rooms-web-visits OK: ${finished()}`);
} finally {
	end();
	if (browser != null) await browser.close().catch(() => {});
	await reapOwned();
}
Deno.exit(0);
