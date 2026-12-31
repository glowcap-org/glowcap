// Count visits through the real projection. Setup and teardown are unmeasured.
import { fixture, room } from "../ui/session/state_writer/fixture.ts";
import * as state from "../../web/ui/state/all.ts";
import type { Conv } from "../../web/ui/state/chat/conversation.ts";

export function projectionCost(conversations: number, displayedLines: number, changeHeld = false) {
	let conversationVisits = 0;
	let lineIdReads = 0;
	let historyWrites = 0;
	const f = fixture();
	try {
		const rows = Array.from({ length: conversations }, (_, index) => ({
			...room(),
			id: `conversation-${index}`,
			name: `room-${index}`,
			lines: Array.from({ length: displayedLines / 2 }, (_, at) => ({
				get id() {
					lineIdReads++;
					return 2 * at + 1;
				},
				handle: `line-${index}-${at}`,
			})),
		}));
		f.current.intent.conversations = rows;
		f.current.intent.active = rows[0].id;
		f.apply();
		for (const row of rows) {
			const conversation = state.convByPersistId(f.tab.store, row.id)!;
			for (let at = 0; at < displayedLines; at++) {
				state.deliver(f.tab.store, conversation.key, {
					...state.chatItem(f.tab.store, "peer", "retained line", false),
					lineId: at + 1,
					held: changeHeld ? at % 2 !== 0 : at % 2 === 0,
				});
			}
		}
		const countValues = (convs: ReadonlyMap<string, Conv>) => {
			const values = convs.values.bind(convs);
			convs.values = () => {
				const iterator = values();
				const counted = new Proxy(iterator, {
					get(target, property) {
						if (property === Symbol.iterator) return () => counted;
						if (property === "next") {
							return () => {
								const result = target.next();
								if (!result.done) conversationVisits++;
								return result;
							};
						}
						const value = Reflect.get(target, property);
						return typeof value === "function" ? value.bind(target) : value;
					},
				});
				return counted;
			};
		};
		const set = f.tab.store.set.bind(f.tab.store);
		f.tab.store.set = (patch) => {
			if (patch.convs) countValues(patch.convs);
			if (patch.histories) historyWrites++;
			set(patch);
		};
		f.tab.store.set({ convs: new Map(f.tab.store.get().convs) });
		conversationVisits = 0;
		lineIdReads = 0;
		f.apply();
		const visits = conversationVisits;
		for (const row of rows) {
			const conversation = state.convByPersistId(f.tab.store, row.id)!;
			const history = state.historyOf(f.tab.store, conversation.key);
			if (history.some((item, at) => item.kind !== "chat" || item.held !== (at % 2 === 0))) {
				throw new Error("projection changed exact displayed line custody");
			}
		}
		return { conversations, displayedLines, conversationVisits: visits, lineIdReads, historyWrites };
	} finally {
		f.close();
	}
}
