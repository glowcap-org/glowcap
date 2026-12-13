import { assertEquals } from "@std/assert";
import { explicitBound, implicitBound, withValue } from "./bound.ts";

Deno.test("a bound inherits until an explicit edit stores the new value", () => {
	const inherited = implicitBound(7);
	assertEquals(implicitBound(), { value: 0, explicit: false });
	assertEquals(inherited, { value: 7, explicit: false });
	assertEquals(explicitBound(5), { value: 5, explicit: true });
	assertEquals(withValue(inherited, 12), { value: 12, explicit: true });
	assertEquals(withValue(explicitBound(5), -0), { value: -0, explicit: true });
	assertEquals(inherited, { value: 7, explicit: false });
});
