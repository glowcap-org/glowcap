// A list whose rows can be ticked, to act on several at once.

export const ticksAll = "Select all";
/** The box over a list with some rows ticked, which ticks the rest. */
export function ticksRest(count: number): string {
	return `${count} selected. Select all.`;
}
/** The box over a list with every row ticked, which takes every tick away. */
export function ticksClear(count: number): string {
	return `${count} selected. Clear the selection.`;
}
export function ticksChosen(count: number): string {
	return `${count} selected`;
}
export function tickRow(name: string): string {
	return `Select ${name}`;
}
