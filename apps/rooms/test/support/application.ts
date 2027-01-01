// Tests exercise the production Rust exports without constructing a live Host.
// A proof's page has no files to read, so it asks the server that sent it.
import { loadApplication } from "../../web/ui/rust/application.ts";

let ready: Promise<void> | null = null;
export function initializeApplication(): Promise<void> {
	return ready ??= (async () => {
		const artifact = "Deno" in globalThis
			? await Deno.readFile(new URL("../../../../zig-out/wasm/rooms/rooms_browser_bg.wasm", import.meta.url))
			: fetch("/rooms.wasm");
		await loadApplication(artifact);
	})();
}
