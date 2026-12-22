// Which forms on the page hold changes nobody has saved.
//
// A form says so with `useUnsavedForm`, or with `useChangeGroup` when it also
// asks before it is left. A reload the page starts by itself reads it here,
// outside React, so it waits instead of taking a half-typed form with it. One
// the reader asks for reads it too, as does leaving the page, and each asks
// before it takes the form.

export class UnsavedForms {
	readonly #forms = new Map<symbol, string | null>();
	readonly #listeners = new Set<() => void>();

	/** Whether any form holds unsaved changes. */
	get any(): boolean {
		return this.#forms.size > 0;
	}

	/** Whether any form but the named ones holds unsaved changes. */
	anyBut(names: readonly string[]): boolean {
		return [...this.#forms.values()].some((name) => name === null || !names.includes(name));
	}

	/** Say whether `form` holds unsaved changes, and what it is called. */
	readonly mark = (form: symbol, unsaved: boolean, name: string | null = null): void => {
		const before = this.any;
		if (unsaved) this.#forms.set(form, name);
		else this.#forms.delete(form);
		if (this.any !== before) { for (const listener of [...this.#listeners]) listener(); }
	};

	/** Call `listener` whenever `any` changes. Returns the stop. */
	subscribe(listener: () => void): () => void {
		this.#listeners.add(listener);
		return () => void this.#listeners.delete(listener);
	}
}
