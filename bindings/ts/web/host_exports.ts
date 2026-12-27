/** JS exposes the name and arity of a Wasm function. The archive fingerprints
 * and the layout descriptor cover the ABI information JS cannot inspect. */
export function requireFunctions<T extends Record<string, (...args: never[]) => unknown>>(
	exports: WebAssembly.Exports,
	arities: { [K in keyof T]: Parameters<T[K]>["length"] },
): asserts exports is WebAssembly.Exports & T {
	for (const [name, arity] of Object.entries(arities)) {
		const fn = exports[name];
		if (typeof fn !== "function" || fn.length !== arity) {
			throw new Error("glowcap web: incompatible Wasm export " + name);
		}
	}
}

type HostFunctions = {
	glowcap_wasm_alloc(len: number): number;
	glowcap_wasm_free(ptr: number, len: number): void;
	glowcap_wasm_abi_layout(out: number, cap: number): number;
	glowcap_wasm_behavior_trampoline_addr(): number;
	glowcap_wasm_hosted_free_trampoline_addr(): number;
};

function requireMemory(
	exports: WebAssembly.Exports,
): asserts exports is WebAssembly.Exports & { memory: WebAssembly.Memory } {
	if (!(exports.memory instanceof WebAssembly.Memory)) throw new Error("glowcap web: missing Wasm memory");
}

export function hostExports(exports: WebAssembly.Exports) {
	requireMemory(exports);
	requireFunctions<HostFunctions>(exports, {
		glowcap_wasm_alloc: 1,
		glowcap_wasm_free: 2,
		glowcap_wasm_abi_layout: 2,
		glowcap_wasm_behavior_trampoline_addr: 0,
		glowcap_wasm_hosted_free_trampoline_addr: 0,
	});
	return exports;
}
