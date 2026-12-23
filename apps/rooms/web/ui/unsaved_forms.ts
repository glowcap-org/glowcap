// Which forms on the page hold changes nobody has saved.
//
// A form says so with `useUnsavedForm`, or with `useChangeGroup` when it also
// asks before it is left. A reload the page starts by itself reads it here,
// outside React, so it waits instead of taking a half-typed form with it. One
// the reader asks for reads it too, as does leaving the page, and each asks
// before it takes the form.

export class UnsavedForms {
	readonly #forms = new Map<
		symbol,
		{ readonly name: string | null; readonly onPage: boolean; readonly begun: number }
	>();
	#begun = 0;
	readonly #listeners = new Set<() => void>();

	/** Whether any form holds unsaved changes. */
	get any(): boolean {
		return this.#forms.size > 0;
	}

	/** Whether a form that goes with the page holds unsaved changes. */
	get onPage(): boolean {
		return [...this.#forms.values()].some(({ onPage }) => onPage);
	}

	/** How many forms but the named ones hold unsaved changes. */
	countBut(names: readonly string[]): number {
		return [...this.#forms.values()].filter(({ name }) => name === null || !names.includes(name)).length;
	}

	/** Asked now, and answered whenever it is called: whether a form that goes
	 * with the page has been started since and still holds its changes. */
	since(): () => boolean {
		const asked = this.#begun;
		return () => [...this.#forms.values()].some(({ onPage, begun }) => onPage && begun > asked);
	}

	/** Say whether `form` holds unsaved changes, what it is called, and whether
	 * moving the page drops it. */
	readonly mark = (form: symbol, unsaved: boolean, name: string | null = null, onPage = false): void => {
		const before = this.any;
		if (unsaved) this.#forms.set(form, { name, onPage, begun: ++this.#begun });
		else this.#forms.delete(form);
		if (this.any !== before) { for (const listener of [...this.#listeners]) listener(); }
	};

	/** Call `listener` whenever `any` changes. Returns the stop. */
	subscribe(listener: () => void): () => void {
		this.#listeners.add(listener);
		return () => void this.#listeners.delete(listener);
	}
}
