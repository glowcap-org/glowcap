// Production directory gestures reuse exact directory custody: a reach of a
// held directory changes its nickname or its route, a home offer follows one
// rule, and a room link joins its exact authority without a directory fetch.
import { assert, assertEquals } from "../assert.ts";
import { fixture } from "../support/managed_controller.ts";
import * as store from "../../web/ui/store.ts";
import { NICK_TAKEN, RECEIPTS_FULL, REGISTRATION_UNCERTAIN, SESSION_UNREACHABLE } from "../../lib/failure_data.ts";
import { failureSaid } from "../../lib/text/failure.ts";
import { heldNickname } from "../../web/ui/join_nick.ts";
import { membershipStatus } from "../../web/ui/session/managed/membership_status.ts";
import { snapshot, viewer } from "../support/managed_viewer.ts";
import { LocalRefusal } from "../../lib/text/failure.ts";

Deno.test("managed directory revisit reuses custody and nickname choice is local intent", async () => {
	const f = fixture();
	try {
		assertEquals(await f.controller.reachDirectory(f.route, { kind: "exact", name: "ada" }), "");
		assertEquals(f.calls, []);
		assertEquals(await f.controller.reachDirectory(f.route, { kind: "automatic", base: "visitor" }), "");
		assertEquals(f.calls, [["chooseDirectoryNickname", [f.id, "visitor", "automatic"]]]);
		assertEquals(await f.controller.releaseNick(f.id), "");
		assertEquals(f.calls[1], ["chooseDirectoryNickname", [f.id, "", "exact"]]);
	} finally {
		f.close();
	}
});
/** A page whose session reports directory `f.id` through the membership
 * status the served page installs, and a retry that records each id it sends
 * and waits for the test's report. */
function reporting(f: ReturnType<typeof fixture>) {
	const session = f.page.managedSession;
	assert(session != null, "the page shows its session");
	const status = membershipStatus(f.page.projection, () => {}, session.memberships);
	const failing = (code: string) => ({
		target: { kind: "directory", id: f.id },
		reason: `${code}: the directory refused`,
		failure: { status: -12, reason: "", code, detail: "" },
	});
	const retried: string[] = [];
	session.actions.retryMembership = (id) => {
		retried.push(id);
		return Promise.resolve(retried.length);
	};
	store.openDir(f.page.projection, f.id, f.route);
	return { session, status, failing, retried };
}
/** Whether `pending` is still waiting after the page's queued turns. */
async function waiting(pending: Promise<unknown>): Promise<boolean> {
	let settled = false;
	void pending.finally(() => settled = true);
	for (let turn = 0; turn < 4; turn++) await new Promise((resolve) => setTimeout(resolve, 0));
	return !settled;
}
// Retry connection on a directory the session reports failing asks the
// session to retry that registration, whatever the failure: one that waits
// for the person, and one the session retries on a timer, which the press
// retries now. The press waits from the press until the report that answers
// the retry, and settles with that report's outcome: the same failure again,
// or nothing once the registration is under way. A typed address the
// directory is not held by is taken first, and the retry follows it. With
// no failure reported, the press sends no retry.
for (const through of ["held", "typed"] as const) {
	for (const code of [REGISTRATION_UNCERTAIN, NICK_TAKEN, RECEIPTS_FULL, SESSION_UNREACHABLE] as const) {
		Deno.test(`Retry connection settles on the session's answer, ${code} through a ${through} address`, async () => {
			const f = fixture();
			if (through === "typed") f.workspace.directoryRouteHeld = () => Promise.resolve(false);
			const { status, failing, retried } = reporting(f);
			const nick = { kind: "exact", name: "ada" } as const;
			try {
				assertEquals(await f.controller.reachDirectory(f.route, nick), "");
				assertEquals(retried, [], "a directory reported failing nothing is not retried");
				status({ failures: [failing(code)] });
				const again = f.controller.reachDirectory(f.route, nick);
				assert(await waiting(again), "the press waits for the session's answer");
				assertEquals(retried, [f.id]);
				status({ failures: [failing(code)] });
				assert(await waiting(again), "a report that answers no retry leaves it waiting");
				status({ failures: [failing(code)], answered: { [f.id]: retried.length } });
				assertEquals(await again, failureSaid(code), "the answer's failure is the press's outcome");
				const taken = f.controller.reachDirectory(f.route, nick);
				assert(await waiting(taken), "a second press waits again");
				status({ failures: [], answered: { [f.id]: retried.length } });
				assertEquals(await taken, "", "a retry the session takes settles the press");
				assertEquals(retried, [f.id, f.id]);
				const routed = f.calls.filter((call) => call[0] === "directory").length;
				assertEquals(routed, through === "typed" ? 3 : 0, "a typed address is taken before the retry");
			} finally {
				f.close();
			}
		});
	}
}
// A retry whose registration ends unknown again gives the press back with the
// failure's words on the report that answers it. The admission here stays
// silent, so the registration never lands and only a report ends the wait.
// The session reports the retry under way and then answers it, apart or
// before the press returns. Typing a new name ends the same way.
for (const arrival of ["apart", "coalesced", "renamed"] as const) {
	Deno.test(`managed directory reach ends a retry the session reports unknown again, ${arrival}`, async () => {
		const f = fixture();
		const { session, status, failing } = reporting(f);
		const uncertain = failing(REGISTRATION_UNCERTAIN);
		session.actions.retryMembership = () => {
			const answer = () => status({ failures: [uncertain], answered: { [f.id]: 1 } });
			status({ failures: [] });
			if (arrival === "apart") setTimeout(answer, 0);
			else answer();
			return Promise.resolve(1);
		};
		// The session's wait ends on its signal, even one already ended.
		session.directoryReported = (_row, signal) =>
			signal.aborted
				? Promise.resolve()
				: new Promise((resolve) => signal.addEventListener("abort", () => resolve(), { once: true }));
		try {
			status({ failures: [uncertain] });
			const nick = arrival === "renamed"
				? { kind: "exact", name: "grace" } as const
				: { kind: "exact", name: "ada" } as const;
			const said = await f.controller.reachDirectory(f.route, nick);
			assertEquals(said, failureSaid(REGISTRATION_UNCERTAIN));
			const view = f.page.projection.get().dirs.get(f.id);
			assert(view != null && store.directoryRegistrationUncertain(view), "the press is offered again");
		} finally {
			f.close();
		}
	});
}
// The wait a reach makes has no deadline of the page's own: past the page's
// wait for a route, it still waits for the session's report.
Deno.test("a directory registration wait that ends on a report outlasts the page's deadline", async () => {
	const current = snapshot();
	const original = {
		id: "directory",
		access: "access",
		source: "source",
		home: true,
		nick: "ada",
		nickAllocation: "exact" as const,
		standing: null,
	};
	current.intent.directories.push(original);
	const expiring = { now: () => 0, random: () => 0, after: (_ms: number, run: () => void) => (run(), () => {}) };
	const session = viewer({ snapshot: () => Promise.resolve(current) }, undefined, {}, true, expiring);
	await session.readNow();
	try {
		const expired = await session.directoryRegistered(original).then(() => null, (error) => error);
		assert(expired instanceof LocalRefusal, "the page's own wait runs out");
		const reported = new AbortController();
		let settled = false;
		const waiting = session.directoryReported(original, reported.signal).finally(() => settled = true);
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(settled, false, "only a report or the registration ends it");
		reported.abort();
		await waiting;
	} finally {
		await session.close();
	}
});
// Retry connection asks for the nickname choice the directory holds, so a
// failing registration is retried as it stands. A different name or mode
// typed meanwhile is chosen first, then the registration is retried under it.
Deno.test("managed directory reach retries a failing registration under the name asked for", async () => {
	const f = fixture();
	const { session, status, failing, retried } = reporting(f);
	session.actions.retryMembership = (id) => {
		retried.push(id);
		status({ failures: [], answered: { [id]: retried.length } });
		return Promise.resolve(retried.length);
	};
	f.current.intent.directories[0].nickAllocation = "automatic";
	try {
		store.patchDir(f.page.projection, f.id, { requestedNick: "ada", requestedAllocation: "automatic" });
		status({ failures: [failing(REGISTRATION_UNCERTAIN)] });
		const view = f.page.projection.get().dirs.get(f.id);
		assert(view != null, "the directory is shown");
		const held = heldNickname(view);
		assertEquals(held, { kind: "automatic", base: "ada" }, "the press asks for the held choice");
		assertEquals(await f.controller.reachDirectory(f.route, held), "");
		assertEquals(retried, [f.id]);
		assertEquals(f.calls, [], "the nickname choice stays as it was");
		status({ failures: [failing(NICK_TAKEN)] });
		const typed = { kind: "exact", name: "grace" } as const;
		assertEquals(await f.controller.reachDirectory(f.route, typed), "");
		assertEquals(f.calls, [["chooseDirectoryNickname", [f.id, "grace", "exact"]]], "the typed name is chosen");
		assertEquals(retried, [f.id, f.id], "and the registration is retried under it");
	} finally {
		f.close();
	}
});
// A press on a directory the session reports failing nothing still waits for
// its registration. The session reports the row under way from the press
// until its registration settles, so the press is busy on every page, and a
// page that never pressed shows it busy from the report alone.
Deno.test("a directory press with no failure is busy on every page until the session answers it", async () => {
	const f = fixture();
	const { session, status } = reporting(f);
	const changed: string[] = [];
	session.actions.membershipChanged = (id) => {
		changed.push(id);
		return Promise.resolve(changed.length);
	};
	const busy = () => f.page.projection.get().membershipBusy.has(f.id);
	try {
		const pressed = f.controller.reachDirectory(f.route, { kind: "exact", name: "grace" });
		assert(await waiting(pressed), "the press waits for the session's answer");
		assertEquals(changed, [f.id], "the session is told the row changed");
		assert(busy(), "the press is busy");
		status({ failures: [], retrying: [f.id] });
		assert(busy(), "a report with the change under way keeps it busy");
		status({ failures: [], answered: { [f.id]: 1 } });
		assertEquals(await pressed, "");
		assert(!busy(), "the answered press is free");
		status({ failures: [], retrying: [f.id] });
		assert(busy(), "a change another page pressed is busy here");
	} finally {
		f.close();
	}
});
// A typed address the held directory is not reached through re-acquires it
// through that address instead of changing the nickname on the held route.
// The home offer follows the rule a new directory's does: the workspace keeps
// the held mark, and the offer takes it only where no directory is home.
Deno.test("managed directory reach re-routes a held directory through an address it is not held by", async () => {
	const f = fixture();
	f.workspace.directoryRouteHeld = () => Promise.resolve(false);
	try {
		const nick = { kind: "exact", name: "ada" } as const;
		assertEquals(await f.controller.reachDirectory(f.route, nick, { home: true }), "");
		assertEquals(f.calls, [["directory", f.id, f.route, nick, false]]);
		f.current.intent.directories[0].home = false;
		assertEquals(await f.controller.reachDirectory(f.route, nick, { home: true }), "");
		assertEquals(f.calls[1], ["directory", f.id, f.route, nick, true]);
	} finally {
		f.close();
	}
});
// A re-route that fails leaves the held directory as it was and says why.
Deno.test("managed directory reach says why a re-route failed and changes nothing else", async () => {
	const f = fixture();
	const session = f.page.managedSession;
	assert(session != null, "the page shows its session");
	f.workspace.directoryRouteHeld = () => Promise.resolve(false);
	session.actions.directory = () => Promise.reject(new Error("The relay did not answer"));
	try {
		const said = await f.controller.reachDirectory(f.route, { kind: "exact", name: "ada" });
		assert(said.includes("The relay did not answer"), said);
		assertEquals(f.calls, []);
		assertEquals(f.current.intent.directories[0].nick, "ada");
		assertEquals(f.page.projection.get().convs.size, 0);
	} finally {
		f.close();
	}
});
// The served directory becomes home only in a session with no home directory.
for (const holding of ["home", "other", "none"] as const) {
	Deno.test(`managed room link joins the exact authority without fetching it as a directory, holding=${holding}`, async () => {
		const f = fixture();
		if (holding === "other") f.current.intent.directories[0].home = false;
		if (holding === "none") f.current.intent.directories.length = 0;
		try {
			const link = "ocapn://127.0.0.1%3A1234.tcp/s/ZXhhY3Qtcm9vbQ";
			assertEquals(await f.controller.join({ address: link, room: "shared" }, { kind: "exact", name: "ada" }), {
				ok: true,
			});
			assertEquals(f.calls, [["roomLink", f.id, link, "shared", {
				route: f.route,
				nick: { kind: "exact", name: "ada" },
				home: holding !== "home",
			}], ["select", ["room"]]]);
		} finally {
			f.close();
		}
	});
}

for (const holding of ["home", "none"] as const) {
	for (const offered of [true, false]) {
		Deno.test(`reaching a directory takes the home offer only without a home, holding=${holding} offered=${offered}`, async () => {
			const f = fixture();
			if (holding === "none") f.current.intent.directories[0].home = false;
			try {
				const other = "127.0.0.1:5678";
				const nick = { kind: "exact", name: "ada" } as const;
				// The fake holds no row afterward, so only the reach itself is read.
				await f.controller.reachDirectory(other, nick, { home: offered });
				const reached = f.calls.find((call) => call[0] === "directory");
				assertEquals(reached?.[4], offered && holding === "none");
			} finally {
				f.close();
			}
		});
	}
}

Deno.test("choosing a home directory names the row, or none", async () => {
	const f = fixture();
	try {
		assertEquals(await f.controller.chooseHomeDirectory(f.id), "");
		assertEquals(await f.controller.chooseHomeDirectory(null), "");
		assertEquals(f.calls, [["chooseHomeDirectory", [f.id]], ["chooseHomeDirectory", [""]]]);
	} finally {
		f.close();
	}
});
