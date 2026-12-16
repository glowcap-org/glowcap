---
name: bend-laws
description: >-
  Use for Bend laws, deterministic property coverage, and migrating test or
  fuzz cases that exercise the same rule.
---

# Bend laws

Bend checks proof models under `test/`. Keep it in the proof toolchain.

1. **Find the contract.** Name the owning code and read the spec or decision
   that defines its behavior. Start with the [existing books](../../../test/README.md#bend-proofs).
   Look for a rule over values, paths, or schedules. Start deterministic
   coverage with that law and extend its existing book where one owns it.
   When touching existing tests, group the cases that exercise the same
   guarantee and migrate them to one quantified law when the model can
   cover the guarantee faithfully.
2. **State the law.** Put the model and laws beside the owning tests.
   Follow the [release laws](../../../test/engine/held_resolution_laws/LAWS.bend)
   and their [proof bodies](../../../test/engine/held_resolution_laws/PROOF.bend).

   Start from the observation that must survive a whole class of changes.
   Prefer a property of every schedule, partition, route, or reachable state
   over one theorem per example. Use an independent description of the
   expected outcome. A function equal to its own definition can miss the same
   defect twice. Pair safety with progress when refusal or dropping all work
   would otherwise satisfy the law. Exhibit a reachable accepting case for
   conditional guarantees.

   Quantify over relevant inputs and histories. State how the model treats
   limits such as integer overflow and missing state. Prove allowed and
   refused cases where the rule has both. Share lemmas through the owning
   book or `test/support/`.

   An assumption is a missing variable or an unproved constant.

   - When a law holds only if a peer, a schedule, a size, or a clock
     behaves, quantify over that behavior. Prove the law for all of it, or
     state the refusal for the part that fails.
   - A limit or default is a constant with a range. Prove the law for every
     value in the range, give the range its own law, and hold the code's
     constant inside it with a witness.
   - Take a security law's statement from the security policy or the spec,
     never from what the code does. A law edited to fit the code proves the
     defect.
   - What cannot become a variable is code the model does not cover, which
     names its witness, or part of the trusted base in the threat model's
     [rule table](../../../docs/threat-model.md#what-proves-each-rule). A
     security rule's row there changes with the law that proves it.
3. **Tie it to the implementation.** Use a compact Zig witness for each
   distinct path, or [compare with Bend](../../../test/loam/access/policy_laws/bounds/table_test.zig)
   when the model supplies expected results. Map the existing cases to the
   law and its witnesses. Remove repeated fixtures once that evidence
   exercises their guarantees.

   Keep implementation checks for allocation, copying, timing, parsing,
   cryptography, foreign code, live interop, and durable effects. Keep
   regression inputs until an implementation check covers their failure.
   Benchmarks own the figures published on the site.
4. **Prove it fails for the right reason.** In scratch, change the model
   to violate each new guarantee. Confirm the verifier reports the false
   law, then run the original book and the focused Zig witnesses. Then plant
   the defect the law forbids in a scratch copy of the code and confirm a
   witness fails. A law no code change can fail protects nothing. When a
   proof needs a fix, check the law against its spec before changing it.
5. **Wire the book.** Register the entry point in
   [ci/bend_books.py](../../../ci/bend_books.py). Each book covers its own
   directory. Add the witness and implementation paths to its inputs. Link the book from
   [test/README.md](../../../test/README.md). Run the shared phase before
   handing off.

The devcontainer front selects pinned Bend and its verification kernel on
demand. Run one book with the same deadline and verdict CI uses.

```sh
.agents/skills/work/bin/glowcap-dev bash .devcontainer/bin/tools.sh exec bend -- \
  python3 tools/run-with-timeout.py --quiet-success --kill-after 2s 30s \
  bend test/engine/held_resolution_laws/PROOF.bend --verdict
```

Run all registered books through
`.agents/skills/work/bin/glowcap-dev python3 ci/gates.py run bend-proofs`.
