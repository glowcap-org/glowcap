// Which directory a row belongs to: the authority the Rust application reads
// from its address.

export type DirId = string & { readonly __dir: unique symbol };

export function dirId(locator: string): DirId {
	return locator as DirId;
}
