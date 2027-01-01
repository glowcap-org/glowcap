import "./match_media.ts";
import { snapshot } from "../support/viewer.ts";
import { RoomOpenings } from "../../web/ui/session/rooms/openings.ts";
import { SessionNavigation } from "../../web/ui/session/workspace/navigation.ts";
import { initializeApplication } from "../support/application.ts";
import type { RoomsSession } from "../../web/ui/session/session.ts";
import type { SessionHistory } from "../../web/ui/session/lines/history.ts";
import type { RoomInfo } from "../../lib/directory_publications.ts";
import type { SessionRequests } from "../../web/ui/session/requests.ts";
import type { SessionOperation } from "../../web/ui/session/changes/operation.ts";
import type { RoomsManagedWorkspace } from "../../../../zig-out/wasm/rooms/rooms_browser.js";
import { assert } from "../assert.ts";
import { fakeHandle } from "./attached_link.ts";
const { RoomsTab } = await import("../../web/ui/session/tab.ts");
const { createSessionActs } = await import("../../web/ui/session/create_session_acts.ts");
const { presentationFiles } = await import("../../web/ui/session/lines/files.ts");
const { directoryId } = await import("../../web/ui/rust/application.ts");
const state = await import("../../web/ui/state/all.ts");
await initializeApplication();
export function fixture(
	listed: RoomInfo[] = [],
	duringRead: () => void = () => {},
	create: () => Promise<string> = () => Promise.resolve("room"),
) {
	const tab = new RoomsTab();
	const current = snapshot();
	const route = "127.0.0.1:1234";
	const id = directoryId(route);
	assert(id != null, "the route names a directory");
	current.intent.directories.push({
		id,
		access: "exact-directory",
		home: true,
		nick: "ada",
		nickAllocation: "exact",
		standing: null,
	});
	const calls: unknown[][] = [];
	// Requests the link carries now, and listings read outside one, which a
	// connection lost under would not charge to the link.
	let requests = 0;
	let readsOutside = 0;
	const workspace = fakeHandle<RoomsManagedWorkspace>({
		// The one held directory is reached through its own route and no other.
		directoryRouteHeld: (directory: string, through: string) =>
			Promise.resolve(directory === id && through === route),
		standingInListed: () => Promise.resolve(undefined),
		directoryReader: (directory: string) => {
			calls.push(["directoryReader", directory]);
			return Promise.resolve({
				namedRooms: () => {
					if (requests === 0) readsOutside++;
					duringRead();
					return Promise.resolve(listed);
				},
				free: () => calls.push(["freeReader"]),
			});
		},
	});
	const session = fakeHandle<RoomsSession>({
		current,
		readBeforeSending: () => Promise.resolve(current),
		readNow: () => Promise.resolve(current),
		candidateBeforeSending: () => Promise.resolve(structuredClone(current)),
		directoryRegistered: () => Promise.resolve(),
		permits: () => true,
		command: (name: string, args: string[] = []) => {
			calls.push([name, args]);
			return Promise.resolve(fakeHandle<SessionOperation>({}));
		},
		completeResult: () => Promise.resolve(),
		request: async <T>(call: (held: RoomsManagedWorkspace) => Promise<T>) => {
			requests++;
			try {
				return await call(workspace);
			} finally {
				requests--;
			}
		},
		onRelink: () => () => {},
		requests: fakeHandle<SessionRequests>({
			registrationFailure: () => undefined,
			replace: () => Promise.resolve(),
			retryMembership: () => Promise.resolve(),
			publicRoom: (...args: unknown[]) => {
				calls.push(["publicRoom", ...args.slice(0, 3)]);
				return Promise.resolve("room");
			},
			directory: (...args: unknown[]) => {
				calls.push(["directory", ...args.slice(0, 4)]);
				return Promise.resolve();
			},
			run: (name: string, args: string[] = []) => {
				calls.push([name, args]);
				return Promise.resolve();
			},
			roomLink: (...args: unknown[]) => {
				calls.push(["roomLink", ...args.slice(0, 4)]);
				return Promise.resolve("room");
			},
			createRoom: (...args: unknown[]) => {
				calls.push(["createRoom", ...args.slice(0, 3)]);
				return create();
			},
		}),
	});
	Object.assign(session, { navigation: new SessionNavigation(session), openings: new RoomOpenings(session) });
	session.navigation.select = (id: string) => {
		calls.push(["select", [id]]);
		return Promise.resolve();
	};
	tab.session = session;
	const files = presentationFiles(tab.store);
	tab.store.set({ server: { base: "https://rooms.test/", chosen: false, directory: route } });
	const acts = createSessionActs(
		tab,
		{ setTheme() {}, showRoster() {}, aboutConversation() {}, aboutDirectory() {}, reachFor() {} },
		session,
		files,
		fakeHandle<SessionHistory>({ refresh: () => Promise.resolve() }),
	);
	const close = () => {
		files.close();
		for (const key of [...tab.store.get().convs.keys()]) state.forgetConv(tab.store, key);
	};
	return {
		tab,
		session,
		id,
		route,
		calls,
		current,
		workspace,
		acts,
		readsOutside: () => readsOutside,
		close,
		[Symbol.dispose]: close,
		/** For a test that leaves an opening running. */
		[Symbol.asyncDispose]: async () => {
			await session.openings.close();
			close();
		},
	};
}
