// Configuration and archive selection are changes to the workspace, each checked
// against the revision it was made on.
// Exported display data carries no authority. Imports cannot restore it by ID.
import type { RoomsTabParts } from "../tab.ts";
import type { RoomsSession } from "../session.ts";
import type { WorkspaceActs } from "../acts.ts";
import { type Coordinate, fieldKey, type WorkspaceIntent } from "../model.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import { outcome } from "../changes/outcome.ts";
import { coverForReload, finishCommittedMove, uncoverReload } from "../../browser/opening_screen.ts";
import { writeDmMode } from "../../server/dm_transport.ts";
import { viewPreferences } from "../../state/view/view_preferences.ts";
import { parseRoomsViewState } from "../../../../lib/view_state.ts";

type Configuration = Pick<
	WorkspaceActs,
	| "applySettings"
	| "exportRoomsState"
	| "importRoomsState"
	| "clearRoomsState"
	| "setKeepHistory"
	| "takeArchivePeer"
	| "retryHistory"
	| "useOwnedArchive"
>;
export function workspaceActs(
	tab: RoomsTabParts,
	session: RoomsSession,
	retryHistory: () => Promise<void>,
): Configuration {
	return {
		applySettings: async (next) => {
			coverForReload();
			try {
				const current = await session.readBeforeSending();
				const dm = next.dm ?? current.intent.connection;
				await session.requests.run("chooseConnection", [dm]);
				const url = new URL(location.href);
				writeDmMode(url, dm);
				// The router counts Back and Forward from the state it keeps here.
				history.replaceState(history.state, "", url);
			} catch (error) {
				uncoverReload();
				throw error;
			}
			await finishCommittedMove(() => session.close());
		},
		exportRoomsState: async (includeCapabilities = false) => {
			if (includeCapabilities) {
				const exported: { revision: string; intent: WorkspaceIntent; coordinates: Coordinate[] } = await session
					.request((
						workspace,
					) => workspace.exportConfiguration());
				const imports: { coordinate: Coordinate; uri: string }[] = [];
				for (const coordinate of exported.coordinates) {
					const uri: string | null = await session.request((workspace) =>
						workspace.custodyRecipe(JSON.stringify(coordinate))
					);
					if (uri == null) {
						throw new LocalRefusal("export-incomplete", {
							cause: `no durable recipe for the selected ${coordinate.role}`,
						});
					}
					imports.push({ coordinate, uri });
				}
				if ((await session.readNow()).revision !== exported.revision) {
					throw new LocalRefusal("export-changed");
				}
				return JSON.stringify(
					{
						version: 1,
						kind: "rooms-configuration",
						intent: exported.intent,
						imports,
						view: viewPreferences(tab.store),
					},
					null,
					2,
				);
			}
			const intent = session.current?.intent;
			if (intent == null) throw new LocalRefusal("workspace-unavailable");
			return JSON.stringify(
				{
					version: 1,
					kind: "rooms-presentation",
					directories: intent.directories.map((row) => ({ id: row.id, nick: row.nick })),
					conversations: intent.conversations.map((row) => ({
						kind: row.kind,
						id: row.id,
						directory: row.directory,
						label: row.kind === "room" ? row.name : row.peer,
						draft: row.draft,
					})),
					standing: intent.standing,
					ignored: intent.ignored,
					view: viewPreferences(tab.store),
				},
				null,
				2,
			);
		},
		importRoomsState: (raw) =>
			outcome(async () => {
				let data: unknown;
				try {
					data = JSON.parse(raw);
				} catch (cause) {
					if (!(cause instanceof SyntaxError)) throw cause;
					throw new LocalRefusal("not-export", { cause });
				}
				if (
					data == null || typeof data !== "object" || !("version" in data) || data.version !== 1 ||
					!("kind" in data)
				) throw new LocalRefusal("not-export");
				const view = "view" in data ? data.view : null;
				const configuration = Object.fromEntries(Object.entries(data).filter(([key]) => key !== "view"));
				const preferences = view == null ? null : parseRoomsViewState(view);
				const encoded = JSON.stringify(configuration);
				if (data.kind !== "rooms-configuration" && data.kind !== "rooms-presentation") {
					throw new LocalRefusal("not-export");
				}
				await session.requests.importState(encoded, data.kind === "rooms-presentation");
				if (preferences != null) {
					tab.store.set(preferences);
				}
			}),
		clearRoomsState: () => outcome(() => session.requests.clear()),
		setKeepHistory: async (keep) => {
			await session.requests.run("chooseHistoryRetention", [String(keep)]);
		},
		takeArchivePeer: (uri) =>
			outcome(async () => {
				const snapshot = await session.candidateBeforeSending();
				const access = fieldKey();
				snapshot.intent.archive = access;
				snapshot.intent.archiveControl = null;
				await session.requests.replace(snapshot, [], [{
					coordinate: { role: "archiveAccess", key: access },
					uri,
				}]);
			}),
		retryHistory: () => outcome(retryHistory),
		useOwnedArchive: async () => {
			const snapshot = await session.candidateBeforeSending();
			snapshot.intent.archive = null;
			snapshot.intent.archiveControl = null;
			await session.requests.replace(snapshot);
		},
	};
}
