// Where the conversations this page is opening go.

export type AcquisitionTarget =
	| {
		readonly kind: "direct";
		readonly directory: string;
		readonly peer: string;
	}
	| { readonly kind: "room"; readonly directory: string; readonly name: string };

/** Where each opening goes: the one the page waits to show under null, and a
 * reconnect under its direct conversation's key. */
export type OpeningsUnderWay = ReadonlyMap<string | null, { readonly target: AcquisitionTarget | null }>;
