import * as tcp from "@glowcap/tcp";

import { INVALID_ARGUMENT } from "@glowcap/abi";

import { GlowcapError, Host, Runtime } from "../../runtime/mod.ts";
import { Netlayer as TcpNetlayer } from "../../tcp/transport.ts";
import { Netlayer as InprocNetlayer } from "@glowcap/inproc";

import { _connectIroh } from "../../iroh/impl.ts";

import { assert } from "./support.ts";

export async function run(): Promise<void> {
	let listenerRefusal: GlowcapError | null = null;
	try {
		await tcp.listen("127.0.0.1", 0);
	} catch (error) {
		if (error instanceof GlowcapError) listenerRefusal = error;
	}
	assert(
		listenerRefusal?.code === INVALID_ARGUMENT &&
			listenerRefusal.message.includes("runtime that can park the loop"),
		"Bun refuses driver listeners before allocating a loop",
	);

	let providerRefusal: GlowcapError | null = null;
	const adopted = new Host();
	try {
		await Runtime.open({ adoptHost: adopted, providers: [tcp.provider({ profiles: [tcp.plain] })] });
	} catch (error) {
		if (error instanceof GlowcapError) providerRefusal = error;
	}
	assert(
		providerRefusal?.code === INVALID_ARGUMENT &&
			providerRefusal.message.includes("runtime that can park the loop"),
		"Bun refuses a Runtime with transport providers before it starts a loop",
	);
	assert(adopted.driverLoop == null, "the refused Runtime left its Host on a driver loop");
	await adopted.close();

	for (
		const [name, open] of [
			["TCP", () => new TcpNetlayer()],
			["inproc", () => new InprocNetlayer()],
		] as const
	) {
		let transportRefusal: Error | null = null;
		try {
			open();
		} catch (error) {
			if (error instanceof Error) transportRefusal = error;
		}
		assert(
			transportRefusal?.message.includes(
				"requires FFI calls to run off the JavaScript event loop",
			) ?? false,
			`Bun refuses the FFI ${name} lifecycle before allocating a handle`,
		);
	}
}
