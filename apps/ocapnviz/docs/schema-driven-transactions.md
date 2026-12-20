---
type: static
description: How delete, rename, paste and duplicate find every reference to an entity through one declared reference graph.
sources:
  - resource: /apps/ocapnviz/src/engine/schema/
  - resource: /apps/ocapnviz/src/engine/edit-session.ts
---

# Schema-driven cascades

Delete, rename, paste, and duplicate must find every reference to an entity before they touch it. The reference graph is
declared once in the schema, and every cascade operation consumes it through one set of discovery primitives. A new event
kind, entity field, or id list is then one declaration.

The code is the authority: `src/engine/schema/` holds `refs.ts`, `edges.ts`, `doc-index.ts`, `walk.ts`, `cascade.ts`,
`clipboard.ts`, `extract.ts`, and `paste.ts`. Transactions live on `EditSession` in `src/engine/edit-session.ts`. The
Engine is the public door.

## Invariants this preserves

1. **The document is the source of truth and the world is a projection.** Every transaction commits to the document.
   `seekTo(clock.t)` rebuilds the world from it. The schema layer touches the document only.
2. **A transaction's state before and after are both schema-valid.** Its middle may be inconsistent, which is why
   validation runs at the transaction boundary rather than per intent.
3. **Atomicity covers the document and the id-mint counter**, so a rollback restores both.
4. **`seekTo(t)` is a pure function of the document.** Cascade walkers may not stash state on the engine that would
   change a later replay. Scratch state, such as paste's remap table, rides in the intent payload.
5. **Subscribers observe committed state**, never a half-applied transaction.
6. **Register every reference.** The compiler checks event and entity edges. Register document indexes by hand.

## Three classes of reference

**Event to entity.** Event payload fields naming an entity id: `peer-joined`'s `peerId`, `session-opened`'s `sessionId`,
`a`, and `b`, `message-sent`'s `messageId`, `sessionId`, `from`, and `to`, and so on.

**Entity to entity.** A session's `a` and `b` name peers. A message's `sessionId` names a session and its `from` and
`to` name peers.

**Document index to entity.** Arrays of ids living elsewhere in the document: `rowOrder`, `rowHidden`, `rowLabelHidden`,
and `rowBodyHidden`, each per category. Any new id list in the document joins this class, and the walker must purge or
rewrite it like any other reference.

## Edge maps

The graph is encoded as TypeScript mapped types, so a missing entry is a compile error.

```ts
type EventEdges = {
  [K in TimelineEvent["kind"]]: ReadonlyArray<EdgeSpec<K>>;
};

type EdgeSpec<K extends TimelineEvent["kind"]> = {
  field: RequiredKeys<Extract<TimelineEvent, { kind: K }>>;
  target: EntityKind;
};
```

Mapping over `TimelineEvent["kind"]` forces every event kind to have an entry, so adding a kind without declaring its
references does not compile. Constraining `field` to `RequiredKeys` forces the field to exist on that variant, so a typo
does not compile either. Optional fields are excluded. Every reference is required, so every cascade policy must produce
a real value and none can leave a dangling reference behind.

Entity edges follow the same shape. Document-index edges are a plain registry instead, because a new index is added by
editing the document's top-level shape and TypeScript cannot force a static registry to track that. Add an entry in `doc-index.ts` and a test for each new index.

## Cascade behaviors

`cascade.ts` and `paste.ts` implement these behaviors.

| Behavior       | Used by                            | What it does at the edge                                 |
| -------------- | ---------------------------------- | -------------------------------------------------------- |
| drop-dependent | `cascadeDelete`                    | Remove the dependent, and recurse into its own edges.    |
| rewrite        | `cascadeRewrite`                   | Replace the field with a constant new value.             |
| remap          | `cascadePaste`, `engine.duplicate` | Replace via a lookup table. Absent entries pass through. |
| clone-target   | `engine.duplicate`, through paste  | Deep-copy the dependent with fresh ids, and recurse.     |

`cascadePaste` rejects dangling external references before mutation, because that is a validity condition on the whole
incoming payload. Every reference is required, so a valid operation must rewrite its target or remove its dependent.

## How deletion and renaming use the schema

Deleting a peer also removes its sessions and messages. `cascadeDelete` groups the affected ids by kind.
A message can refer to the peer directly and through a session. Either path marks it for deletion once.
After collecting the ids, the editor copies each affected map once and filters each recording source once.
It removes each deleted entity’s history, including events that say the recorder lost sight of it.

Renaming updates definitions, references, indexes and observations. After a rename, `assertNoRefsTo` in
`walk.ts` checks registered entity fields and document indexes for the old id. It cannot detect a missing
registration or a stale observation. Cover those cases in tests when adding a field.

## Transactions

`beginTransaction(label)` and `endTransaction()` bracket a burst of intents. They nest by depth and the outermost label
wins. Everything between them coalesces into one history entry, and a transaction that changed nothing pushes no entry
at all. A bare `engine.dispatch` is the same thing with an implicit bracket.

Synchronous multi-intent commands use `asOneEdit(engine, label, body)` in `builder/as-one-edit.ts`. Its `finally` closes
the transaction even when the body throws. Gestures that begin and end on different browser events use the explicit
bracket and close it from their teardown path.

Validation before an ordinary intent goes through `engine.validate(intent)`, which answers without touching engine
state. It covers rename collisions and an `add-peer` carrying a user-supplied id, so the Inspector and tool options can
show the error inline. Paste validates its payload inside `cascadePaste` before mutation. Duplicate extracts a payload
and reaches the same path.

Whole-document parsing validates content when it enters from JSON. Hot intents do not pay for a redundant full-document
walk after every pointer move.
