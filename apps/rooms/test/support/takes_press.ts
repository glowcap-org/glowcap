// Whether a control on the page takes a press, read the way the page draws it.

/** A selector fragment matching a control that takes a press: neither
 * `disabled` nor busy. A busy control wears `aria-disabled="true"` while its
 * own work runs, and keeps the keyboard but refuses the press. Append it to a
 * selector, or hand it into `page.evaluate` and test an element with
 * `element.matches(takesPress)`. */
export const takesPress = ':not(:disabled):not([aria-disabled="true"])';
