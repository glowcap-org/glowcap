// How much of the ground shows: the fades that bring it up and take it away,
// and the slow breath of its threads between them. The compositor runs the
// fades, so they cost no drawing. activity.ts owns when a breath may run.

/// <reference lib="dom" />

/** One slow breath of the threads, in and out, in ms. */
const BREATH_MS = 18000;
/** How much of the threads shows at the bottom of a breath. Under reduced
 * motion nothing breathes, so they rest at full. */
const REST = 0.82;

export class Opacity {
	readonly #still = matchMedia("(prefers-reduced-motion: reduce)");
	readonly #shown: readonly HTMLCanvasElement[];
	#rest = this.#resting();
	// The fades that hold each shown canvas where it is until a breath begins.
	#fades: Animation[] = [];
	#began = 0;

	/** `threads` breathe, and `behind` among them half a breath late, so the
	 * depths move apart. `light` only fades. `risen` hears each fade that ran to
	 * its end. */
	constructor(
		private readonly threads: readonly HTMLCanvasElement[],
		private readonly behind: HTMLCanvasElement,
		private readonly light: HTMLCanvasElement,
		private readonly risen: () => void,
	) {
		this.#shown = [...threads, light];
	}

	#resting(): number {
		return this.#still.matches ? 1 : REST;
	}

	#at(canvas: HTMLCanvasElement, level: number): number {
		return (canvas === this.light ? 1 : this.#rest) * level;
	}

	get fading(): boolean {
		return this.#fades[0]?.playState === "running";
	}

	/** Fade each canvas from where it stands to `level` of its full light. */
	fade(level: number, timing: KeyframeAnimationOptions): void {
		const from = this.#shown.map((canvas) => getComputedStyle(canvas).opacity);
		this.stop();
		const fades = this.#shown.map((canvas, k) =>
			canvas.animate([{ opacity: from[k] }, { opacity: this.#at(canvas, level) }], {
				...timing,
				fill: "forwards",
			})
		);
		this.#fades = fades;
		fades[0].finished.then(() => {
			if (this.#fades === fades) this.risen();
		}, () => {
			// tolerant: a cancelled fade has nothing to follow it
		});
	}

	/** Put each canvas at `level` of its full light at once. */
	hold(level: number): void {
		this.stop();
		this.#rest = this.#resting();
		for (const canvas of this.#shown) canvas.style.opacity = String(this.#at(canvas, level));
	}

	/** Hand the threads from their fade to a breath that starts at rest. */
	beginBreath(now: number): void {
		this.#began = now;
		for (const [k, canvas] of this.threads.entries()) {
			canvas.style.opacity = String(this.#rest);
			this.#fades[k]?.cancel();
		}
	}

	/** Stand the threads where the breath has them at `now`. Each breath eases
	 * in and out. */
	breath(now: number): void {
		for (const canvas of this.threads) {
			const t = (now - this.#began) / (BREATH_MS / 2) - (canvas === this.behind ? 1 : 0);
			if (t < 0) continue;
			const x = Math.floor(t) % 2 === 0 ? t % 1 : 1 - (t % 1);
			canvas.style.opacity = String(this.#rest + ((1 - this.#rest) * (1 - Math.cos(Math.PI * x))) / 2);
		}
	}

	stop(): void {
		for (const fade of this.#fades) fade.cancel();
	}
}
