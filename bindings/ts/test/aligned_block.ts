import { ffi } from "../runtime/internal/ffi/runtime.ts";

/** A new block of `size` bytes whose address is a multiple of `alignment`, as
 * a Context allocator must return. A new array's own address is aligned only
 * by chance. */
export function alignedBlock(size: number, alignment: number): Uint8Array {
	const room = new Uint8Array(size + alignment);
	const start = alignment - Number(ffi.pointerOf(room) % BigInt(alignment));
	return room.subarray(start, start + size);
}
