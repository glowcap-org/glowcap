// An open session pair over an in-memory channel, with the partner's reads,
// writes, and end of stream under the test's control.
import { DESIGNATOR_SCHEME_ADDRESS, DESIGNATOR_SCHEME_KEY, INTERNAL, WOULD_BLOCK } from "@glowcap/abi";
import { Context, type ContextAllocator } from "../runtime/context.ts";
import { Host } from "../runtime/host.ts";
import { bareLocator } from "../runtime/locator.ts";
import type { Ptr } from "../runtime/internal/ffi/runtime.ts";
import { type Channel, Session } from "../runtime/session.ts";
import { Ref } from "../runtime/value.ts";
import { real, replacing } from "./host_calls.ts";
import { alignedBlock } from "./aligned_block.ts";
import { assert } from "./assert.ts";
import { channelPair, type PairedChannel, within } from "./channel_pair.ts";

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
		// A Host whose drains still fail would never finish its close.
		if (exporter instanceof BusyHost) exporter.failingPops = 0;
		// best-effort: the test already asserted each session's own outcome.
		await exporter.close().catch(() => {});
		await dialer.close().catch(() => {});
	}
}

/** Hold what the dialed side writes until it includes `marker`, then deliver
 * it together. Call `delivered` when the accepting side takes the last chunk,
 * before it can start its next read. */
export function deliverTogether({ dialSide }: Rig, marker: string, delivered = () => {}): void {
	const held: number[] = [];
	const write = dialSide.write;
	dialSide.write = (data) => {
		held.push(...data);
		if (!new TextDecoder().decode(Uint8Array.from(held)).includes(marker)) return Promise.resolve();
		dialSide.write = write;
		return write(Uint8Array.from(held), delivered);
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
		// The read that took the chunk is still current; only its successor can
		// meet the end and wait for `ended`.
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
	const write: PairedChannel["write"] = channel.write;
	channel.write = async (data: Uint8Array, delivered?: () => void) => {
		stopped ||= new TextDecoder().decode(data).includes(marker);
		if (stopped) {
			parked.resolve();
			await resumed.promise;
		}
		await write(data, delivered);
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

/** Close the accepted session behind three replies, and fail its read `turns`
 * microtasks later, or once the close needs nothing more when that is null. A
 * `waiting` close also has a call the partner never answers. */
export async function failReadUnderClose(
	pending: "finish" | "cancel",
	waiting: boolean,
	turns: number | null,
): Promise<{
	readonly written: number;
	/** The writes through the last frame the partner was owed. */
	readonly owed: number;
	readonly closed: PromiseSettledResult<void>;
	readonly lost: Error;
}> {
	const lost = new Error("the read failed");
	let writes = 0;
	let written = 0;
	let offered = 0;
	let owed = 0;
	let closed: PromiseSettledResult<void> = { status: "fulfilled", value: undefined };
	await withRig(async (rig) => {
		const { accepted, acceptSide, dialed } = rig;
		const names = ["first", "second", "last"];
		for (const name of names) accepted.host.publish(name, () => null);
		dialed.host.publish("ask", () => new Promise<null>(() => {}));
		const asked = waiting ? outcome(accepted.send(await accepted.fetch("ask"), "ask", []).then(() => {})) : null;
		await new Promise((resolve) => setTimeout(resolve, 1));
		const parked = Promise.withResolvers<void>();
		const resumed = Promise.withResolvers<void>();
		const write = acceptSide.write;
		acceptSide.write = (data) => {
			parked.resolve();
			offered++;
			// A frame's prefix comes first, so its body moves the mark past both.
			if (/op:(deliver|listen)/.test(new TextDecoder().decode(data))) owed = offered;
			// Each write takes a few turns, so the read can fail during it.
			const writing = resumed.promise.then(() => null).then(() => write(data));
			// tolerant: the writer reads this rejection from the same promise.
			void writing.then(() => writes++, () => {});
			return writing;
		};
		const read = Promise.withResolvers<never>();
		// Counted in the same turn that the serve loop sees the failure.
		void read.promise.catch(() => written = writes);
		deliverTogether(rig, "last", () => acceptSide.read = () => read.promise);
		const fetched = Promise.allSettled(names.map((name) => dialed.fetch(name)));
		await within(parked.promise, 2_000, "the first reply's write");
		await new Promise((resolve) => setTimeout(resolve, 1));
		const closing = outcome(accepted.close(pending === "finish" ? { pending, graceMs: null } : { pending }));
		resumed.resolve();
		if (turns === null) await new Promise((resolve) => setTimeout(resolve, 5));
		else for (let turn = 0; turn < turns; turn++) await null;
		read.reject(lost);
		closed = await within(closing, 2_000, `the close whose read failed at turn ${turns}`);
		const served = await within(rig.acceptedServing, 2_000, "serve");
		assert(served.status === closed.status, `turn ${turns}: serve was ${served.status}`);
		// best-effort: the partner may still be writing to the channel that closed.
		await outcome(dialed.close());
		await fetched;
		if (asked !== null) await within(asked, 2_000, "the unanswered call");
	});
	return { written, owed, closed, lost };
}

/** A Host whose action drains each last until `hold` settles, whose next
 * `failingPops` pops run out of memory, and whose next `failingActions` popped
 * actions for a session fail. */
export class BusyHost extends Host {
	hold: (() => Promise<void>) | null = null;
	failingPops = 0;
	failingActions = 0;
	/** When each failed pop ran, on `performance.now`. */
	readonly failedAt: number[] = [];

	override nextAction(out: Uint8Array): number {
		if (this.failingPops === 0) return super.nextAction(out);
		this.failingPops--;
		this.failedAt.push(performance.now());
		return INTERNAL;
	}

	override getSession(ptr: Ptr): Session | undefined {
		if (this.failingActions === 0) return super.getSession(ptr);
		this.failingActions--;
		throw new Error("the action failed");
	}

	/** How many failures of `operation` the Host's record gained. */
	failuresOf(operation: string): number {
		return this.takeFailures().filter((failure) => failure.operation === operation).length;
	}

	protected override async _drainActions(): Promise<void> {
		await super._drainActions();
		await this.hold?.();
	}
}

/** A Context allocator that has no memory while `starving`. */
export class StarvingAllocator implements ContextAllocator {
	starving = false;

	alloc(size: number, alignment: number): Uint8Array {
		if (this.starving) throw new RangeError("out of memory");
		return alignedBlock(size, alignment);
	}

	free(): void {}
}

/** Open a sealed session whose dialing Host has no memory for the next take
 * once `starve` is called, and give `check` both sides. */
export async function withSealedPair(
	starvesHello: boolean,
	check: (pair: {
		readonly dialed: Session;
		readonly accepted: Session;
		readonly refused: number[];
		starve(): Promise<void>;
	}) => Promise<void>,
): Promise<void> {
	const allocator = new StarvingAllocator();
	using context = Context.withAllocator(allocator);
	const dialer = new Host(undefined, { context });
	const accepter = new Host();
	const refused: number[] = [];
	let blocked = Promise.withResolvers<void>();
	let armed = starvesHello;
	let target: Ptr | null = null;
	const starvingTake = (session: Ptr, ...rest: unknown[]) => {
		target ??= session;
		allocator.starving = armed && session === target;
		const result = real.glowcap_host_session_take_packet(session, ...rest);
		if (allocator.starving && result !== WOULD_BLOCK) {
			refused.push(result);
			blocked.resolve();
			armed = false;
		}
		allocator.starving = false;
		return result;
	};
	try {
		await replacing({ glowcap_host_session_take_packet: starvingTake }, async () => {
			// No handshake budget: a virtual clock would spend it before the retry.
			const designator = accepter.sealedDesignator();
			accepter.setAdvertisedLocator(bareLocator("noise-tcp", designator));
			dialer.setAdvertisedLocator(bareLocator("noise-tcp", dialer.sealedDesignator()));
			const [dialSide, acceptSide] = channelPair(1 << 16);
			const [dialed, accepted] = await Promise.all([
				Session.establishDialedLocator(dialer, bareLocator("noise-tcp", designator), dialSide, null, null),
				Session.establishAccepted(accepter, {
					transport: "noise-tcp",
					designatorScheme: DESIGNATOR_SCHEME_KEY,
					serverDesignator: designator,
					channel: acceptSide,
					verifiedChannelKey: null,
				}, null),
			]);
			await check({
				dialed,
				accepted,
				refused,
				starve() {
					blocked = Promise.withResolvers<void>();
					armed = true;
					return blocked.promise;
				},
			});
		});
	} finally {
		// best-effort: the test already asserted each session's own outcome.
		await dialer.close().catch(() => {});
		await accepter.close().catch(() => {});
	}
}
