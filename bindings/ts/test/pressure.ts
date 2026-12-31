// A replayable stream of choices for the binding witnesses. Keep each
// input independent so a failing history can be replayed by its seed.
export function pressureChoices(seed: number) {
	let state = Math.imul(seed + 1, 0x9e3779b9);
	return (count: number): number => {
		state = (Math.imul(1664525, state) + 1013904223) >>> 0;
		return Math.floor((state / 2 ** 32) * count);
	};
}
