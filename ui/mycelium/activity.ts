// Mycelium's drawing and recurring light share one activity lifetime.
// Hidden pages, reduced motion, and device loss cancel every scheduled tick.
// Dimming stops ambient light and breathing but keeps pointer responses.
// A modal dialog over the ground stops ambient light, breathing and pointer
// responses. Light already alight finishes its run, so the ground settles
// behind the dialog's cover instead of cutting off.
// One MutationObserver watches every `open` attribute in the document, so
// a `<details>` or `<dialog>` that opens or closes costs one selector query.
// With no modal dialog open, other page changes cost nothing. With one open
// it also watches for removed nodes, and each batch of page changes costs
// one query.

/** Whether this browser answers `:modal`. Without it the selector throws,
 * so there the ground is never covered. */
const HAS_MODAL = typeof CSS !== "undefined" && CSS.supports("selector(:modal)");

/** A modal dialog owns the viewport, including its unpainted backdrop. */
function modalOpen(): boolean {
	return document.querySelector("dialog:modal") !== null;
}

interface Effects {
	ready(): boolean;
	frame(now: number): boolean;
	ambient(): void;
	breath(now: number): void;
	/** A dialog has covered the ground. */
	settle(): void;
	suspend(): void;
	resume(): void;
}

export class Activity {
	readonly #motion = matchMedia("(prefers-reduced-motion: reduce)");
	#stopped = false;
	#dimmed = false;
	#covered = false;
	readonly #dialogs: MutationObserver | undefined;
	#frame = 0;
	#ambient: ReturnType<typeof setTimeout> | undefined;
	#breathing: ReturnType<typeof setTimeout> | undefined;

	constructor(private readonly effects: Effects) {
		document.addEventListener("visibilitychange", this.refresh);
		this.#motion.addEventListener("change", this.refresh);
		if (HAS_MODAL) {
			this.#covered = modalOpen();
			this.#dialogs = new MutationObserver(this.#reread);
			this.#watch();
		}
	}

	#watch(): void {
		this.#dialogs?.observe(document.documentElement, {
			attributes: true,
			attributeFilter: ["open"],
			subtree: true,
			childList: this.#covered,
		});
	}

	readonly #reread = () => {
		const covered = modalOpen();
		if (covered === this.#covered) return;
		this.#covered = covered;
		this.#watch();
		if (!this.active) return;
		if (covered) {
			clearTimeout(this.#ambient);
			this.cancelBreath();
			this.effects.settle();
		} else this.effects.resume();
	};

	get active(): boolean {
		return !this.#stopped && !document.hidden && !this.#motion.matches && this.effects.ready();
	}

	/** Whether new light may start: ambient, breathing, or a pointer's. */
	get lively(): boolean {
		return this.active && !this.#covered;
	}

	readonly refresh = () => {
		if (this.#stopped) return;
		this.cancelFrame();
		this.cancelBreath();
		clearTimeout(this.#ambient);
		this.effects.suspend();
		if (this.active) this.effects.resume();
	};

	wake(): void {
		if (!this.active || this.#frame !== 0) return;
		this.#frame = requestAnimationFrame((now) => {
			this.#frame = 0;
			if (this.active && this.effects.frame(now)) this.wake();
		});
	}

	cancelFrame(): void {
		cancelAnimationFrame(this.#frame);
		this.#frame = 0;
	}

	scheduleAmbient(delay = 2200 + Math.random() * 3800): void {
		clearTimeout(this.#ambient);
		if (!this.lively || this.#dimmed) return;
		this.#ambient = setTimeout(() => {
			if (!this.lively || this.#dimmed) return;
			this.effects.ambient();
			this.scheduleAmbient();
		}, delay);
	}

	breathe(): void {
		this.cancelBreath();
		if (!this.lively || this.#dimmed) return;
		this.effects.breath(performance.now());
		// At the steepest part of a breath, opacity changes by one 8-bit
		// channel step in 125 ms. Faster ticks would repeat the same shade.
		this.#breathing = setTimeout(() => this.breathe(), 125);
	}

	cancelBreath(): void {
		clearTimeout(this.#breathing);
	}

	setDimmed(dimmed: boolean): void {
		this.#dimmed = dimmed;
		if (dimmed) {
			clearTimeout(this.#ambient);
			this.cancelBreath();
		}
	}

	stop(): void {
		this.#stopped = true;
		this.cancelFrame();
		this.cancelBreath();
		clearTimeout(this.#ambient);
		document.removeEventListener("visibilitychange", this.refresh);
		this.#motion.removeEventListener("change", this.refresh);
		this.#dialogs?.disconnect();
	}
}
