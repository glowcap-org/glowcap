// Which forms on the page hold changes nobody has saved.
//
// A form says so with `useUnsavedForm`, or with `useChangeGroup` when it also
// asks before it is left. A reload the page starts by itself reads it here,
// outside React, so it waits instead of taking a half-typed form with it.

export class UnsavedForms {
	readonly #forms = new Set<symbol>();
	readonly #listeners = new Set<() => void>();

	/** Whether any form holds unsaved changes. */
	get any(): boolean {
		return this.#forms.size > 0;
	}

	/** Say whether `form` holds unsaved changes. */
	readonly mark = (form: symbol, unsaved: boolean): void => {
		const before = this.any;
		if (unsaved) this.#forms.add(form);
		else this.#forms.delete(form);
		if (this.any !== before) { for (const listener of [...this.#listeners]) listener(); }
	};

	/** Call `listener` whenever `any` changes. Returns the stop. */
	subscribe(listener: () => void): () => void {
		this.#listeners.add(listener);
		return () => void this.#listeners.delete(listener);
	}
}
