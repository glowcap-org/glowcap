// An open session pair over an in-memory channel, with the partner's reads,
// writes, and end of stream under the test's control.
import { DESIGNATOR_SCHEME_ADDRESS } from "@glowcap/abi";
import { Host } from "../runtime/host.ts";
import { bareLocator } from "../runtime/locator.ts";
import { type Channel, Session } from "../runtime/session.ts";
import { Ref } from "../runtime/value.ts";
import { assert } from "./assert.ts";
import { channelPair, type PairedChannel } from "./channel_pair.ts";

const TELLS = 5;

/** An open session pair, the accepted side of which has published "service".
 * A call to it tells the caller's object `TELLS` times and then replies. */
export interface Rig {
	readonly accepted: Session;
	readonly dialed: Session;
	readonly acceptSide: Channel;
	readonly dialSide: PairedChannel;
	readonly service: Ref;
	/** Every tell the caller's object heard, in order. */
	readonly heard: unknown[];
	readonly acceptedServing: Promise<PromiseSettledResult<void>>;
	readonly dialedServing: Promise<PromiseSettledResult<void>>;
}

export async function outcome(serving: Promise<void>): Promise<PromiseSettledResult<void>> {
	const [result] = await Promise.allSettled([serving]);
	return result;
}

export async function withRig(
	check: (rig: Rig) => Promise<void>,
	wrapAccepted: (channel: Channel) => Channel = (channel) => channel,
	outboundHighWaterBytes?: number,
	exporter = new Host(),
): Promise<void> {
	const dialer = new Host();
	if (outboundHighWaterBytes != null) exporter.setSessionLimits({ outboundHighWaterBytes });
	exporter.publish("service", (_verb, args) => {
		const [caller] = args;
		assert(caller instanceof Ref, "the call carried no object to tell");
		for (let index = 0; index < TELLS; index++) exporter.tell(caller, "note", [BigInt(index)]);
		return "done";
	});
	try {
		const [dialSide, inner] = channelPair(1 << 16);
		const acceptSide = wrapAccepted(inner);
		const designator = "127.0.0.1:9018";
		const [accepted, dialed] = await Promise.all([
			Session.establishAccepted(exporter, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: designator,
				channel: acceptSide,
				verifiedChannelKey: null,
			}, 5_000),
			Session.establishDialedLocator(dialer, bareLocator("tcp", designator), dialSide, 5_000, null),
		]);
		const acceptedServing = outcome(accepted.serve());
		const dialedServing = outcome(dialed.serve());
		const service = await dialed.fetch("service");
		assert(service instanceof Ref, "the fetch settled without a capability");
		await check({ accepted, dialed, acceptSide, dialSide, service, heard: [], acceptedServing, dialedServing });
	} finally {
		// best-effort: the test already asserted each session's own outcome.
		await exporter.close().catch(() => {});
		await dialer.close().catch(() => {});
	}
}

/** Hold what the dialed side writes until it includes `marker`, then deliver
 * it all as one chunk and call `delivered`. */
export function deliverTogether({ dialSide }: Rig, marker: string, delivered = () => {}): void {
	const held: number[] = [];
	const write = dialSide.write;
	dialSide.write = (data) => {
		held.push(...data);
		if (!new TextDecoder().decode(Uint8Array.from(held)).includes(marker)) return Promise.resolve();
		dialSide.write = write;
		const sent = write(Uint8Array.from(held));
		delivered();
		return sent;
	};
}

/** Deliver what the dialed side writes through `marker` as one chunk, and end
 * the stream right behind it. The read that finds the end waits for `ended`,
 * and fails if it does. */
export function endBehind(rig: Rig, marker: string, ended: () => void | Promise<void> = () => {}): void {
	const { acceptSide, dialSide } = rig;
	deliverTogether(rig, marker, () => {
		// A partner that ended its stream writes nothing more. A failed write
		// here would end its session before it read what is on the way.
		dialSide.write = () => Promise.resolve();
		dialSide.endWrites();
		// A read that is already parked takes the chunk, so it never meets the end.
		const read = acceptSide.read;
		acceptSide.read = async () => {
			const chunk = await read();
			if (chunk === null) await ended();
			return chunk;
		};
	});
}

/** Hold the first write that includes `marker`, and every later one, until
 * `resume`, as a reader that has stopped does. */
export function holdWrites(channel: Channel, marker = ""): { readonly parked: Promise<void>; resume(): void } {
	const parked = Promise.withResolvers<void>();
	const resumed = Promise.withResolvers<void>();
	let stopped = false;
	const write = channel.write;
	channel.write = async (data) => {
		stopped ||= new TextDecoder().decode(data).includes(marker);
		if (stopped) {
			parked.resolve();
			await resumed.promise;
		}
		await write(data);
	};
	return { parked: parked.promise, resume: () => resumed.resolve() };
}

/** Send one call and end the caller's stream right behind its last byte. */
export function callThenEnd(rig: Rig, ended?: () => void): Promise<PromiseSettledResult<unknown>> {
	const { dialed, heard, service } = rig;
	endBehind(rig, "last-argument", ended);
	const inbox = dialed.spawn((_verb, args) => {
		heard.push(args[0]);
		return null;
	});
	const reply = dialed.send(service, "call", [inbox, "last-argument"]);
	return Promise.allSettled([reply]).then(([result]) => result);
}
