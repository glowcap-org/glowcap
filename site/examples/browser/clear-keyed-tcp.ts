import { clearKeyed } from "@glowcap/tcp";
import { init } from "@glowcap/web";

const web = await init({
	wasm: fetch("/glowcap_host.wasm"),
	// A page cannot open raw TCP, so a relay carries the bytes.
	wsUrl: (host, port) => `ws://127.0.0.1:9000/relay?to=${host}:${port}`,
});
await using runtime = web.runtime;
// clear-keyed-tcp is cleartext through the relay. Use WebRTC for a sealed browser path.
const partner = clearKeyed.locator("<64 lowercase hex characters>", "127.0.0.1", 9099);
// From here, the CapTP workflow is transport-independent.
await using session = await runtime.connect(partner);
const greeter = await session.fetch("greeter"); // a capability this peer published
const reply = await session.send(greeter, "greet", ["world"]);
console.log(reply);
