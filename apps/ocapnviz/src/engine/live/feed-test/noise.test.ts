import { assertEquals } from "@std/assert";
import { makeBaseEventConverter } from "../feed.ts";
import { opened, pictureOf, wireName } from "./fixtures.ts";
import { expectKind } from "./harness.ts";

const host = wireName("a");
const sealed = host + wireName("b");

for (const transport of ["noise-relay", "noise-tcp"]) {
	Deno.test(`${transport} joins a sealed dial to the existing host in either reporting order`, () => {
		for (const dialFirst of [true, false]) {
			const convert = makeBaseEventConverter();
			const room = opened(0, "p2/room", host, "rooms", wireName("c"), true);
			const initial = convert(room);
			const dial = { ...opened(1, "p1/dm", "alice", sealed, wireName("d"), true), b_key: host, transport };
			const accept = { ...opened(2, "p2/dm", host, "alice", wireName("d"), true), transport };
			const dm = (dialFirst ? [dial, accept] : [accept, dial]).flatMap(convert);
			const picture = pictureOf([...initial, ...dm]);
			const replay = makeBaseEventConverter();
			for (const event of [room, dial, accept]) {
				replay({ ...event, replay: true });
			}
			assertEquals(pictureOf(replay({ v: 1, sim_t_ns: 3_000_000, kind: "trace.replay-end" })), picture);
			assertEquals(picture.peers.length, 3);
			assertEquals(picture.edges.length, 2);
			const edge = expectKind(dm.find((e) => e.kind === "session-opened"), "session-opened");
			if (dialFirst) {
				assertEquals(edge.b.peer, host);
				assertEquals(edge.b.designator, sealed);
				assertEquals(edge.b.attributedBy, "authenticated-transport");
			} else {
				assertEquals(edge.a.peer, host);
			}
		}
	});
}

Deno.test("an unproved host key cannot attach an endpoint and an omitted key leaves its name intact", () => {
	const unproved = makeBaseEventConverter()({
		...opened(1, "p1/dm", "alice", sealed, wireName("d"), false),
		b_key: host,
	});
	const loose = expectKind(unproved.find((e) => e.kind === "session-opened"), "session-opened");
	assertEquals(loose.b.peer, undefined);
	assertEquals(loose.b.designator, sealed);

	const legacy = makeBaseEventConverter()(opened(1, "p1/dm", "alice", sealed, wireName("d"), true));
	const attached = expectKind(legacy.find((e) => e.kind === "session-opened"), "session-opened");
	assertEquals(attached.b.peer, sealed);
});
