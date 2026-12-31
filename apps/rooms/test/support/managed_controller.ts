import "./match_media.ts";
import { snapshot } from "../support/managed_viewer.ts";
import { ManagedOpenings } from "../../web/ui/session/managed/rooms/openings.ts";
import { ManagedNavigation } from "../../web/ui/session/managed/navigation.ts";
import { initializeApplication } from "../support/application.ts";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";
import type { ManagedHistory } from "../../web/ui/session/managed/lines/history.ts";
import type { RoomInfo } from "../../lib/directory_publications.ts";
import type { ManagedActions } from "../../web/ui/session/managed/actions.ts";
import type { ManagedOperation } from "../../web/ui/session/managed/changes/operation.ts";
import type { RoomsManagedWorkspace } from "../../../../zig-out/wasm/rooms/rooms_browser.js";
import { assert } from "../assert.ts";
import { fakeHandle } from "./managed_link.ts";
const { RoomsPage } = await import("../../web/ui/page.ts");
const { createManagedController } = await import("../../web/ui/session/managed/controller.ts");
const { presentationFiles } = await import("../../web/ui/session/managed/lines/files.ts");
const { directoryId } = await import("../../web/ui/application.ts");
const store = await import("../../web/ui/store.ts");
await initializeApplication();
export function fixture(
	listed: RoomInfo[] = [],
	duringRead: () => void = () => {},
	create: () => Promise<string> = () => Promise.resolve("room"),
) {
	const page = new RoomsPage();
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
	const session = fakeHandle<ManagedRoomsSession>({
		current,
		readBeforeSending: () => Promise.resolve(current),
		readNow: () => Promise.resolve(current),
		candidateBeforeSending: () => Promise.resolve(structuredClone(current)),
		directoryRegistered: () => Promise.resolve(),
		permits: () => true,
		command: (name: string, args: string[] = []) => {
			calls.push([name, args]);
			return Promise.resolve(fakeHandle<ManagedOperation>({}));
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
		actions: fakeHandle<ManagedActions>({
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
	Object.assign(session, { navigation: new ManagedNavigation(session), openings: new ManagedOpenings(session) });
	session.navigation.select = (id: string) => {
		calls.push(["select", [id]]);
		return Promise.resolve();
	};
	page.managedSession = session;
	const files = presentationFiles(page.projection);
	page.projection.set({ server: { base: "https://rooms.test/", chosen: false, directory: route } });
	const controller = createManagedController(
		page,
		{ setTheme() {}, showRoster() {}, aboutConversation() {}, aboutDirectory() {}, reachFor() {} },
		session,
		files,
		fakeHandle<ManagedHistory>({ refresh: () => Promise.resolve() }),
	);
	const close = () => {
		files.close();
		for (const key of [...page.projection.get().convs.keys()]) store.forgetConv(page.projection, key);
	};
	return {
		page,
		session,
		id,
		route,
		calls,
		current,
		workspace,
		controller,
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
