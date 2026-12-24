// A stream that ends while the session still holds received input fails its
// serve loop with the Host's cause, after the teardown has run.
import { DESIGNATOR_SCHEME_ADDRESS, SESSION } from "@glowcap/abi";
import { GlowcapError } from "../errors.ts";
import { Host } from "../host.ts";
import { bareLocator } from "../locator.ts";
import { Session } from "../session.ts";
import { assert } from "../../test/assert.ts";
import { channelPair, within } from "../../test/channel_pair.ts";

Deno.test("an end of stream that discards received input fails serve after teardown", async () => {
	const server = new Host();
	const client = new Host();
	// Any queued reply is at the high-water mark, so the first fetch answered
	// holds the ones behind it.
	server.setSessionLimits({ outboundHighWaterBytes: 1 });
	const settled: Promise<unknown>[] = [];
	try {
		const [dialSide, acceptSide] = channelPair(1 << 16);
		const designator = "127.0.0.1:9017";
		const [accepted, dialed] = await Promise.all([
			Session.establishAccepted(server, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: designator,
				channel: acceptSide,
				verifiedChannelKey: null,
			}, 5_000),
			Session.establishDialedLocator(client, bareLocator("tcp", designator), dialSide, 5_000, null),
		]);
		// Collect six fetches, then deliver them in one read and end the stream.
		const held: number[] = [];
		const collected = Promise.withResolvers<void>();
		dialSide.write = (data) => {
			held.push(...data);
			if (new TextDecoder().decode(Uint8Array.from(held)).includes("name-5")) collected.resolve();
			return Promise.resolve();
		};
		for (let index = 0; index < 6; index++) settled.push(dialed.fetch(`name-${index}`).catch(() => {}));
		await within(collected.promise, 1_000, "six fetches written");
		const chunks: Array<Uint8Array | null> = [Uint8Array.from(held), null];
		acceptSide.read = () => Promise.resolve(chunks.shift() ?? null);
		const stopped = Promise.withResolvers<void>();
		acceptSide.write = () => stopped.promise.then(() => Promise.reject(new Error("channel closed")));
		let closes = 0;
		const closeChannel = acceptSide.close;
		acceptSide.close = () => {
			closes++;
			stopped.resolve();
			return closeChannel();
		};
		// The drain that follows the report settles what the retirement broke.
		let drained = false;
		const settleActions = server.settleActions;
		server.settleActions = async () => {
			await settleActions.call(server);
			if (closes === 0) drained = true;
		};

		const [served] = await Promise.allSettled([within(accepted.serve(), 2_000, "serve past its stream")]);
		assert(
			served.status === "rejected" && served.reason instanceof GlowcapError,
			"serve resolved over discarded input",
		);
		assert(
			served.reason.code === SESSION && served.reason.message.includes("ReceivedInputDiscarded"),
			`serve reported ${String(served.reason)}`,
		);
		assert(drained, "the failed report skipped the action drain");
		assert(closes === 1, `the failed report left ${closes} channel closes`);
	} finally {
		await server.close().catch(() => {});
		await client.close().catch(() => {});
		await Promise.all(settled);
	}
});
