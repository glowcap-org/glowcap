// A move that changes which session this browser answers to commits when its
// selection or setting lands. After that the page must reload even if the
// session's teardown refuses. Reporting the refusal instead would leave a
// stopped session behind the button, and every retry would meet "This
// workspace is closed". The tab's own choice is recorded before the selection,
// because a browser that refuses it afterward could not take the selection back.
// Saved data this version can't read is said by setup's notice alone, whichever
// press first meets it.
/// <reference lib="dom" />
import type { OpenOrigin } from "../../../../web/ui/state/open_session.ts";
import "../../../support/match_media.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import { snapshot } from "../../../support/viewer.ts";
import { RoomsSession } from "../../../../web/ui/session/session.ts";
import type { AppActs } from "../../../../web/ui/state/app_acts.ts";
import { refusalText } from "../../../../lib/text/failure.ts";
import { browserFailure } from "../../../support/browser_failure.ts";
import { ROOMS_FAILURES } from "../../../../lib/generated/failure_data.ts";
import { SESSION_STATE_UNREADABLE, SESSION_UNREACHABLE } from "../../../../lib/error_codes.ts";
import { fakeHandle } from "../../../support/attached_link.ts";
import { PAGE_STATE, withPageGlobals } from "../../../support/page_globals.ts";
import { ACTIVE_VIEW } from "../../../../web/ui/session/model.ts";
import type {
	RoomsManagedApplication,
	RoomsManagedWorkspace,
} from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";
const { RoomsTab } = await import("../../../../web/ui/session/tab.ts");
const { workspaceChosen } = await import("../../../../web/ui/session/workspace/workspace_choice.ts");
const { createAppActs } = await import("../../../../web/ui/app/create_app_acts.ts");
const { workspaceActs } = await import("../../../../web/ui/session/workspace/workspace_acts.ts");
const { noteSessionOpenFailure } = await import("../../../../web/ui/state/view/chrome.ts");
const { finishCoveredReload } = await import("../../../../web/ui/browser/opening_screen.ts");
const { SessionStartupFailure, openOn } = await import("../../../../web/ui/session/open.ts");

/** A session whose selection and settings land, then whose teardown refuses:
 * what an attached session with an unreachable peer does. */
function brokenAttachedSession() {
	const calls: unknown[][] = [];
	const current = snapshot();
	const session = {
		readBeforeSending: () => Promise.resolve(current),
		readNow: () => Promise.resolve(current),
		selection: {
			select: (uri: string | null) => {
				calls.push(["select", uri]);
				return Promise.resolve();
			},
		},
		requests: {
			run: (...args: unknown[]) => {
				calls.push(args);
				return Promise.resolve();
			},
		},
		close: () => {
			calls.push(["close"]);
			return Promise.reject(new Error("the attached peer is unreachable"));
		},
	} as unknown as RoomsSession;
	return { session, calls };
}

Deno.test("a page sent to the front starts there, over the address its last session stood at", async () => {
	await withPageGlobals((reloads, kept) => {
		Object.assign(location, { pathname: "/room/lobby", href: "https://rooms.test/room/lobby" });
		finishCoveredReload(true);
		assertEquals(reloads(), 1);
		assertEquals(
			kept(),
			{ idx: PAGE_STATE.idx },
			"Back counts from the entry's place, and its key would read as a front the reader chose",
		);
		return Promise.resolve();
	});
});

for (const move of ["leaveRoomsSession", "selectLocalRoomsSession", "attachRoomsSession"] as const) {
	Deno.test(`a committed ${move} reloads even when the session's teardown refuses`, async () => {
		await withPageGlobals(async (reloads) => {
			const tab = new RoomsTab();
			const { session, calls } = brokenAttachedSession();
			tab.session = session;
			const app = createAppActs(
				tab,
				() => {},
				() => "/",
				() => Promise.reject(new Error("unexpected workspace open")),
			);
			const uri = move === "attachRoomsSession" ? "ocapn://other" : null;
			const why = move === "attachRoomsSession"
				? await app.attachRoomsSession("ocapn://other")
				: await app[move]();
			assertEquals(why, "");
			assertEquals(calls, [["select", uri], ["close"]]);
			assertEquals(reloads(), 1);
		});
	});
}

/** Replace the browser's two storage areas for one test. */
async function withStorage(local: Partial<Storage>, run: () => Promise<void>): Promise<void> {
	const kept = new Map<string, string>();
	const memory = {
		getItem: (key: string) => kept.get(key) ?? null,
		setItem: (key: string, value: string) => void kept.set(key, value),
		removeItem: (key: string) => void kept.delete(key),
	};
	const prior = ["localStorage", "sessionStorage"].map((name) =>
		[name, Object.getOwnPropertyDescriptor(globalThis, name)] as const
	);
	Object.defineProperty(globalThis, "sessionStorage", { configurable: true, value: memory });
	Object.defineProperty(globalThis, "localStorage", { configurable: true, value: { ...memory, ...local } });
	try {
		await run();
	} finally {
		for (const [name, descriptor] of prior) {
			if (descriptor != null) Object.defineProperty(globalThis, name, descriptor);
			else Reflect.deleteProperty(globalThis, name);
		}
	}
}

Deno.test("a move whose choice the browser refuses to keep selects nothing", async () => {
	const refusing = {
		setItem: () => {
			throw new DOMException("Quota exceeded.", "QuotaExceededError");
		},
	};
	await withStorage(refusing, () =>
		withPageGlobals(async (reloads) => {
			const tab = new RoomsTab();
			const { session, calls } = brokenAttachedSession();
			tab.session = session;
			const app = createAppActs(tab, () => {}, () => "/", () => Promise.reject(new Error("unused")));
			const why = await app.attachRoomsSession("ocapn://other");
			assert(why.includes("local-storage-blocked"), why);
			assertEquals(calls, [], "the selection stays where the tab's choice says it is");
			assertEquals(reloads(), 0);
		}));
});

Deno.test("a selection that does not land puts the tab's choice back", async () => {
	await withStorage({}, () =>
		withPageGlobals(async (reloads) => {
			const tab = new RoomsTab();
			const { session } = brokenAttachedSession();
			tab.session = session;
			const app = createAppActs(tab, () => {}, () => "/", () => Promise.reject(new Error("unused")));
			assertEquals(await app.selectLocalRoomsSession(), "");
			assertEquals(workspaceChosen(), true);
			session.selection.select = () => Promise.reject(new Error("the session refused"));
			assert((await app.leaveRoomsSession()) !== "", "the refusal is the move's own");
			assertEquals(workspaceChosen(), true, "the next load opens the session this tab still holds");
			assertEquals(reloads(), 1, "only the first move left the page");
		}));
});

const unreadable = () => browserFailure(-12, "unreadable", SESSION_STATE_UNREADABLE);
/** Each setup press that opens this browser's saved session. */
const opening: Record<string, (app: AppActs) => Promise<string>> = {
	"Use this browser": (app) => app.selectLocalRoomsSession(),
	"Attach": (app) => app.attachRoomsSession("ocapn://other"),
};
for (const [press, run] of Object.entries(opening)) {
	Deno.test(`${press}, the first to meet saved data this version can't read, leaves it to setup's notice`, async () => {
		await withPageGlobals(async (reloads) => {
			const tab = new RoomsTab();
			// Opening the saved session keeps the fact of its failure, as the page's
			// own opening does.
			const app = createAppActs(tab, () => {}, () => "/", () => {
				const error = unreadable();
				noteSessionOpenFailure(tab.store, error, "this-browser");
				return Promise.reject(error);
			});
			assertEquals(await run(app), "");
			assertEquals(tab.store.get().savedSessionUnreadable, true);
			assertEquals(reloads(), 0);
		});
	});
}

Deno.test("an attached session that cannot read its own saved data is said beside the link", async () => {
	await withPageGlobals(async (reloads) => {
		const tab = new RoomsTab();
		const { session } = brokenAttachedSession();
		session.selection.select = () => Promise.reject(unreadable());
		tab.session = session;
		const app = createAppActs(
			tab,
			() => {},
			() => "/",
			() => Promise.reject(new Error("unused")),
		);
		assert(
			(await app.attachRoomsSession("ocapn://other")).includes(SESSION_STATE_UNREADABLE),
			"the attach names the session's own unreadable data",
		);
		assertEquals(tab.store.get().savedSessionUnreadable, false);
		assertEquals(reloads(), 0);
	});
});

Deno.test("an attach whose session cannot be reached says so beside the link", async () => {
	await withPageGlobals(async (reloads) => {
		const tab = new RoomsTab();
		// `attachWorkspace` dials through `dial_session`, which names a dial that
		// ran out of time `session-unreachable` with no binding status.
		const application = fakeHandle<RoomsManagedApplication>({
			attachWorkspace: () =>
				Promise.reject(browserFailure(null, "Workspace connection timed out", SESSION_UNREACHABLE)),
			close: () => Promise.resolve(),
			free() {},
		});
		const custody = fakeHandle<RoomsManagedWorkspace>({ free() {} });
		const session = new RoomsSession(application, custody, custody, () => {});
		tab.session = session;
		const app = createAppActs(
			tab,
			() => {},
			() => "/",
			() => Promise.reject(new Error("unused")),
		);
		try {
			assertEquals(
				await app.attachRoomsSession("ocapn://other"),
				`${ROOMS_FAILURES["session-unreachable"].summary} ${ROOMS_FAILURES["session-unreachable"].action} ` +
					"(session-unreachable: Workspace connection timed out)",
			);
			assertEquals(reloads(), 0);
		} finally {
			await session.close();
		}
	});
});

Deno.test("applied settings reload even when the session's teardown refuses", async () => {
	await withPageGlobals(async (reloads, kept) => {
		const tab = new RoomsTab();
		const { session, calls } = brokenAttachedSession();
		const actions = workspaceActs(tab, session, () => Promise.resolve());
		await actions.applySettings({ dm: "webrtc" });
		assert(calls.some((call) => call[0] === "chooseConnection"), "the setting was committed before the reload");
		assertEquals(kept(), PAGE_STATE, "Back still knows where this page stands");
		assertEquals(reloads(), 1);
	});
});

Deno.test("unreadable import is refused before session actions", async () => {
	const tab = new RoomsTab();
	const { session, calls } = brokenAttachedSession();
	const actions = workspaceActs(tab, session, () => Promise.resolve());
	for (const raw of ["not JSON", "null", "{}", "[]"]) {
		const why = await actions.importRoomsState(raw);
		assert(why.startsWith("This file isn’t a Rooms session export."), "invalid import escaped its catalog refusal");
		if (raw === "not JSON") assert(why.includes("local-not-export"), "syntax detail retains its refusal code");
	}
	assertEquals(calls, []);
});

/** An application whose own saved session refuses to open when `fails` is
 * "this-browser", and otherwise opens and names an attached session, which
 * refuses to open. Each refuses as saved data this version can't read. */
function failingApplication(fails: OpenOrigin): RoomsManagedApplication {
	const home = snapshot();
	home.intent.accesses = [{ id: ACTIVE_VIEW, access: "attached" }];
	const custody = fakeHandle<RoomsManagedWorkspace>({ snapshot: () => Promise.resolve(home), free: () => {} });
	return fakeHandle<RoomsManagedApplication>({
		workspace: () => fails === "this-browser" ? Promise.reject(unreadable()) : Promise.resolve(custody),
		savedWorkspace: () => Promise.reject(unreadable()),
		close: () => Promise.resolve(),
		free: () => {},
	});
}
const origins: OpenOrigin[] = ["this-browser", "attached"];
for (const origin of origins) {
	Deno.test(`an opening that fails in the ${origin} session keeps the unreadable fact only for this browser's own`, async () => {
		const tab = new RoomsTab();
		const heard: OpenOrigin[] = [];
		const failed = (error: unknown, where: OpenOrigin) => {
			heard.push(where);
			noteSessionOpenFailure(tab.store, error, where);
		};
		const report = () => {};
		const refused = await openOn(failingApplication(origin), report, "saved", failed).then(
			() => null,
			(error) => error,
		);
		assert(refused != null, "the opening fails");
		assertEquals(heard, [origin], "the failure is heard once, with where it arose");
		assertEquals(tab.store.get().savedSessionUnreadable, origin === "this-browser");
	});
}

Deno.test("a full shared session keeps the failed close guard and names the storage owner once", async () => {
	const application = failingApplication("attached");
	const full = () => Promise.reject(browserFailure(-12, "StorageCapacity"));
	application.savedWorkspace = full;
	application.close = full;
	const refused = await openOn(application, () => {}, "saved", () => {}).then(
		() => null,
		(error: unknown) => error,
	);
	assert(refused instanceof SessionStartupFailure, "a failed close must still block reopening");
	assertEquals(refused.code, "local-shared-session-full");
	const message = refusalText(refused);
	assert(message.includes("shared session"), message);
	assert(message.includes("Keep your saved workspace"), message);
	assertEquals(message.split("StorageCapacity").length, 2);
	const local = new SessionStartupFailure(
		browserFailure(-12, "StorageCapacity"),
		new Error("close failed"),
		"this-browser",
	);
	assertEquals(local.code, "local-session-startup-failed");
	assert(refusalText(local).includes("close failed"), "a different cleanup failure must remain visible");
});

Deno.test("a full attached observation closes its link without repeating the refused registration", async () => {
	const application = failingApplication("attached");
	const events: string[] = [];
	const full = browserFailure(-12, "StorageCapacity");
	application.savedWorkspace = () =>
		Promise.resolve(fakeHandle<RoomsManagedWorkspace>({
			prepareObservation: () =>
				Promise.resolve({
					submit: () => {
						events.push("register");
						return Promise.reject(full);
					},
					free: () => events.push("free request"),
				}),
			free() {},
		}));
	application.close = () => {
		events.push("close");
		return Promise.resolve();
	};
	const refused = await openOn(application, () => {}, "saved", (error, origin) => {
		assertEquals(error, full);
		events.push(origin);
	}).then(() => null, (error: unknown) => error);
	assertEquals(events, ["register", "free request", "close", "attached"]);
	assert(!(refused instanceof SessionStartupFailure), "successful cleanup permits another open");
	const message = refusalText(refused);
	assert(message.includes("Keep your saved workspace"), message);
});
