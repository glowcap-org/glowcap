// Production directory gestures reuse exact directory custody: a reach of a
// held directory changes its nickname or its route, a home offer follows one
// rule, and a room link joins its exact authority without a directory fetch.
import { assert, assertEquals } from "../../../support/assert.ts";
import { fixture } from "../../../support/session_acts.ts";
import * as state from "../../../../web/ui/state/all.ts";
import { REGISTRATION_UNCERTAIN } from "../../../../lib/generated/failure_codes.ts";
import { failureSaid } from "../../../../lib/text/failure.ts";
import { heldNickname } from "../../../../web/ui/state/joining/join_nick.ts";

Deno.test("managed directory revisit reuses custody and nickname choice is local intent", async () => {
	const f = fixture();
	try {
		assertEquals(await f.acts.reachDirectory(f.route, { kind: "exact", name: "ada" }), "");
		assertEquals(f.calls, []);
		assertEquals(await f.acts.reachDirectory(f.route, { kind: "automatic", base: "visitor" }), "");
		assertEquals(f.calls, [["chooseDirectoryNickname", [f.id, "visitor", "automatic"]]]);
		assertEquals(await f.acts.releaseNick(f.id), "");
		assertEquals(f.calls[1], ["chooseDirectoryNickname", [f.id, "", "exact"]]);
	} finally {
		f.close();
	}
});
// Choosing a nickname registers again, which replaces the reader's seat in
// every room, so sending the name already held must choose nothing.
Deno.test("the name a directory knows its reader by leaves the nickname choice as it is", async () => {
	const f = fixture();
	try {
		state.openDir(f.tab.store, f.id, f.route);
		f.current.intent.directories[0].nickAllocation = "automatic";
		const held = { requestedNick: "ada", requestedAllocation: "automatic" } as const;
		state.patchDir(f.tab.store, f.id, { ...held, nick: "ada-2", session: "connected" });
		for (const nick of [{ kind: "none" }, { kind: "exact", name: "ada-2" }] as const) {
			assertEquals(await f.acts.reachDirectory(f.route, nick), "");
		}
		assertEquals(f.calls, []);
		assertEquals(await f.acts.reachDirectory(f.route, { kind: "exact", name: "ada" }), "");
		assertEquals(f.calls, [["chooseDirectoryNickname", [f.id, "ada", "exact"]]], "another name was typed");
	} finally {
		f.close();
	}
});
// Reaching a directory under the nickname choice it already holds chooses
// nothing. A different name or mode is chosen first.
Deno.test("managed directory reach keeps an unknown registration under the name asked for", async () => {
	const f = fixture();
	f.current.intent.directories[0].nickAllocation = "automatic";
	try {
		state.openDir(f.tab.store, f.id, f.route);
		state.patchDir(f.tab.store, f.id, {
			requestedNick: "ada",
			requestedAllocation: "automatic",
			session: "disconnected",
			statusText: failureSaid(REGISTRATION_UNCERTAIN),
		});
		const view = f.tab.store.get().dirs.get(f.id);
		assert(view != null, "the directory is shown");
		const held = heldNickname(view);
		assertEquals(held, { kind: "automatic", base: "ada" }, "the press asks for the held choice");
		assertEquals(await f.acts.reachDirectory(f.route, held), "");
		assertEquals(f.calls, [], "the nickname choice stays as it was");
		const typed = { kind: "exact", name: "grace" } as const;
		assertEquals(await f.acts.reachDirectory(f.route, typed), "");
		assertEquals(f.calls, [["chooseDirectoryNickname", [f.id, "grace", "exact"]]], "the typed name is chosen");
	} finally {
		f.close();
	}
});
// The join card offers a directory already held as home while home is away.
Deno.test("managed directory reach makes a held directory home when asked", async () => {
	const f = fixture();
	try {
		const nick = { kind: "exact", name: "ada" } as const;
		assertEquals(await f.acts.reachDirectory(f.route, nick, { home: true }), "");
		assertEquals(f.calls, [], "home stays home");
		f.current.intent.directories[0].home = false;
		assertEquals(await f.acts.reachDirectory(f.route, nick), "");
		assertEquals(f.calls, [], "nobody asked for another home");
		assertEquals(await f.acts.reachDirectory(f.route, nick, { home: true }), "");
		assertEquals(f.calls, [["chooseHomeDirectory", [f.id]]]);
	} finally {
		f.close();
	}
});
// A typed address the held directory is not reached through re-acquires it
// through that address instead of changing the nickname on the held route.
// The home offer follows the rule a new directory's does.
Deno.test("managed directory reach re-routes a held directory through an address it is not held by", async () => {
	const f = fixture();
	f.workspace.directoryRouteHeld = () => Promise.resolve(false);
	try {
		const nick = { kind: "exact", name: "ada" } as const;
		assertEquals(await f.acts.reachDirectory(f.route, nick, { home: true }), "");
		assertEquals(f.calls, [["directory", f.id, f.route, nick, true]]);
		assertEquals(await f.acts.reachDirectory(f.route, nick), "");
		assertEquals(f.calls[1], ["directory", f.id, f.route, nick, false]);
	} finally {
		f.close();
	}
});
// A re-route that fails leaves the held directory as it was and says why.
Deno.test("managed directory reach says why a re-route failed and changes nothing else", async () => {
	const f = fixture();
	const session = f.tab.session;
	assert(session != null, "the page shows its session");
	f.workspace.directoryRouteHeld = () => Promise.resolve(false);
	session.requests.directory = () => Promise.reject(new Error("The relay did not answer"));
	try {
		const said = await f.acts.reachDirectory(f.route, { kind: "exact", name: "ada" });
		assert(said.includes("The relay did not answer"), said);
		assertEquals(f.calls, []);
		assertEquals(f.current.intent.directories[0].nick, "ada");
		assertEquals(f.tab.store.get().convs.size, 0);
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
			assertEquals(await f.acts.join({ address: link, room: "shared" }, { kind: "exact", name: "ada" }), {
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
		Deno.test(`reaching a directory makes it home when asked to, holding=${holding} offered=${offered}`, async () => {
			const f = fixture();
			if (holding === "none") f.current.intent.directories[0].home = false;
			try {
				const other = "127.0.0.1:5678";
				const nick = { kind: "exact", name: "ada" } as const;
				// The fake holds no row afterward, so only the reach itself is read.
				await f.acts.reachDirectory(other, nick, { home: offered });
				const reached = f.calls.find((call) => call[0] === "directory");
				assertEquals(reached?.[4], offered);
			} finally {
				f.close();
			}
		});
	}
}

// A server reset is another directory, which no session holds yet.
Deno.test("the served directory can be made home before this session holds it", async () => {
	const f = fixture();
	try {
		const route = "127.0.0.1:5678";
		const id = f.acts.directoryId(route);
		assert(id != null, "the route names a directory");
		f.tab.store.set({ server: { base: "https://rooms.test/", chosen: false, directory: route } });
		assertEquals(await f.acts.chooseHomeDirectory(id), "");
		assertEquals(f.calls, [["directory", id, route, { kind: "exact", name: "" }, true]]);
	} finally {
		f.close();
	}
});

Deno.test("choosing a home directory names the row, or none", async () => {
	const f = fixture();
	try {
		assertEquals(await f.acts.chooseHomeDirectory(f.id), "");
		assertEquals(await f.acts.chooseHomeDirectory(null), "");
		assertEquals(f.calls, [["chooseHomeDirectory", [f.id]], ["chooseHomeDirectory", [""]]]);
	} finally {
		f.close();
	}
});
