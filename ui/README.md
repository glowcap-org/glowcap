# Shared UI assets

The documentation site and rooms app share the product palette, typefaces, the
single-color mark, the mark's play, the logotype lockup, and the product
vocabulary built from the palette (text-safe accent and teal ink, control radii,
overlay cover, chrome frost):

```text
tokens.css   palette, type, the mark, and shared product and motion tokens
mark.css     how the still mark sits in a box, its bloom, and the wordmark lockup
fonts/       IBM Plex Sans and IBM Plex Mono
mark/        the live mushroom and its shader
mycelium/    the animated background
gpu/         device lifetime and color conversion shared by both renderers
```

Each surface keeps its own layout and component styles. The site is static
HTML, and Rooms is React.

Controls that look alike are not shared CSS. A theme button or a tab strip does
a different job on each surface (folder tabs on a code listing, a mode switch in
settings), and one shared class would be wrong for one of them. Extract a shared
control only when a third glowcap surface needs it. The wordmark lockup is
shared because the Rooms sidebar and the site header show the same logotype.
Shared token *names* still describe separate widgets: `--accent-ink` means
readable accent text on both surfaces.

## Design language

The mushroom, warm palette, and responsive motion give glowcap room to be
playful. The interface earns trust through readable type, familiar controls,
and clear descriptions of what an action changes. The documentation site can
be expressive on arrival. Rooms and ocapnviz carry that character into the
details where people read, work, and make decisions.

- Use italics for the maintainer's voice in the interface. Captions, field
  hints, conversation introductions, and what an empty panel says can speak
  directly to the reader. On the Rooms splash, “Lighting the lantern.” speaks
  in that voice. Use upright text for labels, live status, recovery, and what
  a confirmation says will happen, so the reader can scan them. Set protocol
  values and commands in monospace.
- Use links for navigation and buttons for actions. Use tabs to reveal
  related views and switches for settings that apply when toggled. When help
  text names an existing setting or view, make that phrase an inline way to
  open it. Label actions with a verb and give keyboard focus an immediate,
  visible outline.
- Let the same object move or resize when it changes position or dimensions.
  A dialog, tab, or panel carries the content it opens with. Stable labels,
  captions, and hints take that transition with the surface.
  Navigation lays out the next conversation at its destination width. The
  conversation's entrance fades and rises at that same width.
  Pressing the roster button animates the width change within that view.
- Fade copy in place when it appears or changes on its own. Keep the line and
  its live region mounted on updates. In Rooms, `TextLine` applies this to
  guidance and status, and `Said` applies it to action feedback. Italics mark
  the voice of the copy regardless of how it arrived.
- A placeholder and its result each arrive in the slot they share. Start the
  result's reveal when it can paint, including when an image decodes or a
  canvas draws its first frame. Keep the background steady through that
  handoff.
- Pair a short rise with a fade when a new row or control takes its place.
  Keep the focus ring readable while an opening surface takes the keyboard,
  and respect reduced motion.
- A timed refusal gives its retry countdown a small italic line. The warning
  announces the refusal once and the countdown stays readable as it updates.
- Check the waiting, completed, refused, and canceled states of every action.
  A newly available control fades and travels into its slot. Closing controls
  give up clicks and focus immediately, with a shorter fade out. Let HTML
  disclosures grow with their content where the browser supports it. Keep
  focus rings and text legible throughout the transition.
- Describe state in plain language. Name the next action when the reader
  can take one, and keep protocol terms when they carry a distinction the
  reader needs to understand.

## What belongs here

- **Core tokens:** colors, typefaces, and the mark. Define them once in
  `tokens.css`.
- **Product tokens:** meanings both surfaces share, still in `tokens.css`:
  - `--accent-ink` / `--teal-ink` for words
  - `--accent-fill` / `--on-accent` for a filled amber control
  - `--page-bg` for the warm ground
  - `--type-tiny` through `--type-display` for application chrome (site article
    type stays in rem)
  - `--radius-control` and its siblings
  - `--cover` / `--cover-blur` for a layer over the page (always darkness, not
    theme ink)
  - `--frost` for chrome
  - `--mycelium` / `--mycelium-pulse` for the threads under both pages and the
    light that runs through them

  `zig build source-check` refuses an unclosed comment, string, or brace, a
  token declared inside a comment, and a surface that restates or never uses a
  shared product token ([`ui.zig`](../tools/check/source_check/ui.zig)).
- **Mycelium:** `ui/mycelium/` grows the network of threads
  behind both surfaces on devices with a fine pointer and hover. Touch-first
  devices and browsers without WebGPU use the plain background. Hidden tabs
  and reduced motion stop recurring animation work, and a modal dialog over
  the ground stops its ambient light, breathing and pointer light.

  A page calls `fade()` to take the threads away and `regrow()` to grow them
  back, as Rooms does when its connections drop and return. On the site, which
  scrolls, `startMycelium({ drift: true })` lets each plane rise a little with
  the scroll, nearer ones more, moved by the compositor without redrawing.
  Rooms does not scroll, so its ground holds still. A surface that paints its
  own full-page ground hides it, so a page shows the body's `--page-bg` instead
  of repainting it.
- **Mark lockup:** `mark.css` owns where the still mushroom sits in its box,
  the bloom it takes under the pointer, and the `.wordmark` drawing. A new
  home takes those classes. It does not copy the numbers.
- **Surface tokens:** what a color means on one surface only, such as a
  chat bubble or a syntax color. Define these in that surface from core
  tokens.
- **Component rules:** how a surface draws its own controls. Keep these with
  the surface.

Do not repeat a core value. Use `var(--accent)`, for example, rather than its
hex value. `zig build source-check` catches repeated core colors, including
equivalent `rgb()` and `rgba()` forms. The rooms avatar ramp is exempt because
its fixed tints must support white initials, and `page.css` documents that.

## How the files are shared

Both consumers import the TypeScript renderers directly. Styles and fonts use
symlinks:

- `site/assets/tokens.css`, `site/assets/mark.css`, and `site/assets/fonts/*`
  point here.
- `apps/rooms/web/ui/styles/tokens.css`, `apps/rooms/web/ui/styles/mark.css`, and its
  `fonts/*` point here.

Zine only installs assets referenced by a template. Each font therefore needs a
`<link>` in `site/layouts/templates/base.shtml`, because a `url()` inside
`tokens.css` is not enough. Without the link the browser silently synthesizes
the missing face, since the font uses `font-display: swap`. Name `mark.css` from
the template too, or Zine will not ship it.

The rooms server exposes the linked files through an allowlist. Both surfaces
serve `tokens.css` at their root with `fonts/` beside it, so the relative font
URLs work unchanged. Each page loads `tokens.css` before `mark.css` before its
local stylesheet.

## The mark

There is one mushroom, and it comes from the WebGPU shader in the
`ui/mark/*.ts` modules. Each place that shows it uses one of
three forms, chosen by what the mark is doing there:

- **The live shader**, where the mark is an event. It runs only where it is
  large enough to justify the device work and where arriving is the point:
  the Rooms opening screen, Rooms session setup, and the home page's hero.
- **The still artwork**, where the mark says whose page this is: the tab icon,
  the header and footer lockups, and the project README. The README uses the
  one still version that shows light.
- **The line drawing**, where the mark is one glyph among others: Rooms' two
  mark buttons, a card's lead mark, and the rule at the end of a page.

### Generated files

Every still form is generated from the shader, so the way to change the mark
is to change the shader.

- `zig build gen-mark` renders the shader in the pinned headless browser,
  traces that render, and rewrites all the generated files together.
- `zig build gen-mark-check` renders again and fails if any committed file no
  longer matches. Both steps run only on the machine architecture
  [the generator](../tools/gen/mark/main.ts) names.
- Both steps need a browser, so they run beside `zig build check` rather than
  inside it. `zig build source-check` covers the part that needs no browser:
  it checks that the committed files share one geometry.

The generated files are:

- **`site/assets/mark.svg`**, the standard still artwork. The favicon, the
  square touch icon, the README, and the social card all use it, and the two
  CSS forms below are cut from it.
- **`site/assets/mark-lit.svg`**, the same mushroom with its lamps on. Only the
  project README uses it.
- **The mark blocks in `tokens.css`**, described below.

The still artwork is traced from the shader's cel-shaded render in its settled
pose, so it is exactly four flat fills.

### The lit version

The lamps in `mark-lit.svg` are not a fifth tone. The generator takes them, and
their color, from what the light adds between the lit and unlit renders
([`light.ts`](../tools/gen/mark/light.ts)). SVG has no emission, so the glow is
passes of the lamp shape clipped to the mushroom
([`emit.ts`](../tools/gen/mark/emit.ts)).

### The two CSS forms

`tokens.css` carries the mark in two forms.

**Four masks.** `--mark-silhouette`, `--mark-flesh`, `--mark-shade`, and
`--mark-windows` each cover the same frame. `.icon-mark` stacks four
`.mark-piece` children in one box and paints each with its own tone. Using
masks keeps the drawing as one geometry, so a theme is four colors and
there are never two whole drawings to keep in step.

The tones are measured from the shader in each theme. On the cream background
the flesh and rim come up warm and open, and the windows stay as dark as at
night, because they are holes.

**Linework.** `--mark-line` is the same trace as one-color line art, for the
line drawing above.

- In a control it paints through the mask over `currentColor`, like the
  stroked icons beside it, so it follows the control's color in every state.
- The line is the shader's rim band, so it keeps the shader's varying
  thickness, and a second band from the stalkless cap shows the cap in front
  ([`line.ts`](../tools/gen/mark/line.ts)).
- A card's lead mark and the end-of-page rule are pseudo-elements or bare
  spans, so a mask is the only way to give them the mushroom.
- The windows are filled, not outlined, because those two marks appear at
  twenty to forty pixels, where a small ring would close up.

### Sizing and motion

The picture is a fifth larger than the box it is given, because the shader's
canvas is too. The four percentages on `.mark-piece` in `mark.css` keep a
lockup from shifting when the shader replaces the still mark.

The still mark's only motion is a bloom under the pointer. Light and its timing
belong to the shader. The SVG artwork's tones are measured from the render, so they
are literal values with no theme variants. The mushroom is seen at night, and
its flesh and rim keep their night colors in both themes.

## Light and dark values

Tokens with two values use `light-dark()`:

```css
--ink: light-dark(#3a3027, #f3e6d0);
```

The dark theme, Syrup, is the default. A page is dark unless the reader has
chosen light, whatever the desktop prefers, and `data-theme="light"` is the
only switch. So each surface sets `color-scheme` under one selector,
`:root:not([data-theme="light"])`. `source-check` holds every surface to that
selector and refuses a theme decision based on `prefers-color-scheme`.

The diagram colors work differently. Their SVGs include light fallbacks, and
the stylesheet supplies only dark overrides. Giving those tokens a shared
light value would flatten colors the artwork keeps distinct.

Do not put a plain custom-property declaration before a `light-dark()`
declaration as a fallback. Browsers accept any token sequence in a custom
property, so the second declaration always wins, even where `light-dark()`
later fails.

## Making a change

- **The mark itself:** edit the shader in the
  `ui/mark/*.ts` modules, then run `zig build gen-mark` to
  regenerate the artwork, the favicon, the square icon, and the mark tokens.
- **A shared color or typeface:** edit `tokens.css`.
- **Where the still mark sits in its box, its bloom, or the wordmark:** edit
  `mark.css`.
- **The Rooms opening bloom:** edit `apps/rooms/web/ui/styles/boot.css`.

To see the change:

- The Rooms app reads the stylesheet on each request, so a CSS change needs
  only a browser refresh. A change to `ui/*.ts` needs a server restart,
  because the bundle is built at startup.
- Rebuild the site with `zig build site`, or run `zig build site-serve` while
  editing. Zine reloads content and templates, regenerates the CapTP example
  tabs when `site/examples/` changes, and triggers a CSS reload when
  `ui/tokens.css` or `ui/mark.css` changes.

Run `zig build source-check` before committing.
