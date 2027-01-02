# ci/

What runs on a commit, in one place. A workflow in `.github/workflows/`
declares jobs and the transfers between them, and each step is one command.
The commands are the Python here and `zig build`, so each program has a test
beside it and the YAML reads as a list. A setup that several jobs repeat is a
composite action in [`.github/actions/`](../.github/actions/), each of which
reads its versions from `.devcontainer/pins.sh`. A cache or artifact transfer
stays in its workflow, where its step deadline lives.

| Trigger | Workflow | Runs |
| --- | --- | --- |
| Push to `dev`, pull request, nightly, manual `suite=check` | [check.yml](../.github/workflows/check.yml) | [`plan.py`](plan.py) selects coverage, [devcontainer-image.yml](../.github/workflows/devcontainer-image.yml) prepares the toolchain image, [check-group.yml](../.github/workflows/check-group.yml) runs each selected group, and [`report.py`](report.py) reports the result |
| Nightly, manual `suite=fuzz` | check.yml | `zig build fuzz -Dfuzz-runs=250K`, keeping a finding as an artifact |
| `check` succeeded on a `dev` push | [promote.yml](../.github/workflows/promote.yml) | Fast-forwards `main` to that commit as the promotion app |
| Push to `main`, manual | [pages.yml](../.github/workflows/pages.yml) | Requires the commit's `check` run and that it is still `main`'s tip, builds and deploys the site |
| Tag `v*`, manual rehearsal | [release.yml](../.github/workflows/release.yml) | Requires the commit's `check` run, calls [release-host.yml](../.github/workflows/release-host.yml) once per host to build its archives and Rooms image, and publishes the release and the image; a manual run builds and exercises without publishing |
| Dispatched by release.yml once the release is public, or by hand with a tag | [publish.yml](../.github/workflows/publish.yml) | Publishes the language packages to their registries, one run per tag at a time |
| Weekly, policy file change, manual | [repository-policy.yml](../.github/workflows/repository-policy.yml) | Compares GitHub's settings and rulesets with the committed policy and reports the differences |
| Weekly, manual | [validate-release.yml](../.github/workflows/validate-release.yml) | Installs the newest release from the site on Linux (macOS too on a manual run) and from each registry |
| Weekly, push to `dev` changing `.github/` or `SECURITY.md`, manual | [scorecard.yml](../.github/workflows/scorecard.yml) | Scores the supply chain posture with OpenSSF Scorecard and files findings in code scanning |
| Devcontainer change on `dev` or a pull request, manual | [agent-tools.yml](../.github/workflows/agent-tools.yml) | Cold-installs the pinned coding agents |

## Vocabulary

- A **gate** is one command judged by its exit code.
- A **phase** is the gates one test job runs in order.
- A **group** is the phases that can share one compiled state. Groups with
  build jobs compile a **shard** in each job and hand the combined state to
  their test jobs. A group with zero shards builds on its test runners.
- **Full validation** runs every group and reports `gates`, which the main
  ruleset requires. Ready pull requests with narrower validation report
  `dev-gates`.

## How a run is built

[`plan.py`](plan.py) selects checks from the difference between a pull
request's base and the tree GitHub tests. A follow-up prose edit keeps the
coverage selected by earlier code changes in the same pull request.

When building a GitHub stack against `dev`, keep the top pull request in
draft until all the branches are in place. Draft tips and lower branches run
source checks. Marking the tip ready starts full validation. Its diff against
`dev` selects nightly checks for changes anywhere in the stack.

If you edit a lower branch, restack the branches above it. Before merging,
check that `gates` passed on the latest commit of the top pull request.

Standalone drafts also run source checks and report `draft-checks`.
A delayed draft check can finish alongside a ready run without cancelling it.
Returning a pull request to draft or closing it stops product validation.
The workflow audits workflows and reviews dependencies on drafts and ready
pull requests.

Changing the base starts a new validation run. Re-running a previous check
uses its original revision and runs independently of current pull request
validation. A pull request keeps its original base, and a push is compared
with `main` as it then stands. Phase evidence is named by attempt.

| Changed files in a ready pull request | Linux checks |
| --- | --- |
| Prose under `.agents/`, `docs/`, or `bench/`, `AGENTS.md`, and `CONTRIBUTING.md` | Source |
| The changelog, the maintainer guide, or the build step pages | Source and infrastructure |
| Rooms bot guide, bot process tests, or session process tests | Source and `rooms-peers-test` with the Rooms Rust lint |
| Site content under `site/content/` | Source, site rendering, and site tabs |
| Bend models under `test/` | Source, infrastructure inventory, all Bend proofs and native comparisons |
| Loam | Development baseline plus browser |
| Python or Racket bindings | Development baseline plus bindings, interoperability, and transports |
| Conformance fixtures | Development baseline plus interoperability and transports |
| Shared protocol, runtime, C ABI, Rust, TypeScript, or applications | All development groups |
| Build, CI, a layer's `fuzz_test.zig`, or unclassified files | Full validation |

The [input graph](inputs.py) links changed paths to their consumers. Changes
confined to the Rooms and site inputs run both focused phases. Broad changes
run the owning groups, and an unclassified input requires full validation.
A guide read by the install or version tests also selects infrastructure.
The plan summary shows the matched input domains.

The development baseline covers source, core, runtime, TLS, and shipped
checks. Development and full validation run the runtime on macOS 15
and the Swift 6.4.4 package against a Zig peer on macOS 26. The source, Rooms
process, and site content routes run on Linux. The Rooms bot tests read the
guide to verify rights and stored failure names.

Missing comparison history selects full validation, and a rename counts both
paths. A push to `dev` is compared with `main`, so it covers earlier pushes
that never reached `main`. Pushes to `dev`, pull requests into `main`, nightly
runs, and manual `suite=check` runs always run full validation, which includes bounded mutation
fuzzing. The main ruleset reads `gates` from the run the push to `dev`
started, and that run's success moves `main` to the commit
([Maintaining glowcap](../docs/maintaining.md#promoting-to-main)).

A push or pull request leaves out the heavy phases
[`NIGHTLY` in `groups.py`](groups.py) names, unless a change reaches their
owners or its paths are unknown. Nightly and manual runs include them.

A group's build jobs each compile one shard of what its phases run and hand
the compiled state to one test job per phase, which run side by side. Source
and infrastructure checks compile only their checkers, so they report within
minutes. A failed job does not cancel
its siblings, a failed build still hands its tests what it compiled, and a
failed test does not stop its phase, so one run reports every failing test. A
build that runs out of time ends its phase, because every later gate needs it.
The aggregate requires the planned jobs to pass and links any failures. For
jobs that acquired a runner, it reports completed runner-minutes, time from
job creation to runner start, and elapsed span in the current attempt. It
counts cancellations before runner assignment separately.

The runtime job first runs `zig build runtime-toolchain-check`, which checks
declarations and installed tools. Runtime and TLS each run on one test runner,
where their compiled files are already available. These jobs restore dependency
downloads and compile locally. The shared compiled-state cache belongs to
groups with separate build jobs.

A deadline holds on the slowest machine that runs it: a hosted runner compiles
cold, an order of magnitude slower than a warm workstation. Tests that use
more than half their deadline warn, locally too.

While the image is prepared, one Linux job checks out the pinned submodules,
hands them to the run's other jobs, and fills the Zig package cache on a miss.
The two `build.zig.zon` files name that cache, and a miss starts from the last
one saved, so only a new package reaches its host. Old packages stay in the
cache until someone deletes it with `gh cache delete`.
The groups then start from the same sources even when their Cargo or Deno
dependencies differ. Each runner still checks the submodule pins and asks Zig
to fetch any missing packages.

Every Linux group runs in the same immutable toolchain image, which the
[image workflow](../.github/workflows/devcontainer-image.yml) resolves or
builds once per run. Only trusted `dev` and `main` runs publish an image, and a
pull request with new image inputs hands its build to its jobs as a run-scoped
artifact. Dependency downloads are cached between runs. On a pull request,
groups with separate build jobs also restore Zig and Cargo compile state. A
build stamps checked-out source later than its restored Cargo outputs and hands
that time to its test jobs. Registry dependencies keep their compiled artifacts. Pushes,
nightly runs, and manual checks build cold and save state for later reviews,
so the push that validates `main` reuses nothing compiled. State past a size
limit is dropped, and a job frees the hosted runner's unused SDKs only when it
has less free disk than it needs. Coding-agent installation has a
[separate workflow](../.github/workflows/agent-tools.yml) for devcontainer
changes, so product checks never wait for agent downloads. That workflow and
Pages can start a locally built image by its immutable ID. Only a job that
hands an unpublished image to another runner writes an archive.

The conformance submodules are pinned commits on other forges. One job checks
them out from a cache named by those pins, and clones when a pin moves or the
cache was evicted. A clone that fails waits and tries twice more. The other jobs
take the submodules from that job, so a forge that is down cannot fail them.

The Bend proofs run when their sources, build steps, devcontainer or CI
wiring change, and on nightly and requested checks. The test guide gives the
[local command](../test/README.md#bend-proofs). [The proof inventory](bend_books.py)
lists each entry point and the implementation changes that select it.

## Replaying browser priority

Capture recent `dev` browser matrices with an authenticated GitHub CLI from
this checkout, then replay the local JSON:

```sh
mkdir -p zig-out/scratch
python3 ci/browser_history.py --limit 30 > zig-out/scratch/browser-history.json
.agents/skills/work/bin/glowcap-dev python3 ci/replay.py zig-out/scratch/browser-history.json --slots 2
```

The export uses completed first attempts with a passing shared build and every
browser test phase observed. Use the same phase definitions across a sample
when estimating timing. Each run has its
GitHub run ID (`id`), creation and last phase completion (`start` and `end`
in ISO format with a timezone), and a `phases` object keyed by the six browser
phase names. Each phase has `seconds` of runner time and a `result` of `pass`,
`actionable`, or `unknown`. Mark a failure `actionable` when its logs or a fix
establish the cause, and set `confirmed_at` to when that evidence became
available. Use `unknown` for unclassified failures and timeouts.

The replay compares phase inventory order with estimated failures per runner
hour. It learns from runs that had already finished when the next run was
created. It starts each matrix at one eligibility barrier and reports
simulated time to the first actionable failure and to completion, plus total
runner-seconds. `--slots` models capacity available to these test jobs. The
replay leaves GitHub job order and check requirements alone.

Each run may include `domains`, the input domain names shown by the planner.
Add `--jev-cache zig-out/scratch/jev` to compare the historical order with
cached Jev relevance scores. With `--jev-live` and `TYPESAFE_API_KEY`, cache
misses send the fixed domain labels and phase descriptions to TypeSafe using
`jev-1.14.0`. Scores break ties within the historical priority buckets. An
unavailable answer uses the historical order. Keep reports on the same
history and slot count so the three orders have identical proof coverage.

## Files

| File | Owns | Runs |
| --- | --- | --- |
| [`groups.py`](groups.py) | Every gate, in its phase and group, with its deadline class, and why CI runs no other step | Imported |
| [`plan.py`](plan.py) | Which groups a run needs, from its event and changed paths | Host, `plan` job |
| [`inputs.py`](inputs.py) | Which phases and groups consume each changed path | Imported by `plan.py` |
| [`bend_books.py`](bend_books.py) | Every Bend proof's entry point, and the sources whose changes require it | Imported by `groups.py` |
| [`gates.py`](gates.py) | `fetch` the pinned dependencies, with `--site` for the website's, `compile` a shard, `run` a phase under its deadlines and record the evidence, `summary` the records | Inside the devcontainer, build and test jobs |
| [`state.py`](state.py) | The compiled state a build job packs and a test job restores, bounded by size and free disk | Host, build and test jobs |
| [`report.py`](report.py) | The one required result, from every job's outcome | Host, `gates` job |
| [`image.py`](image.py) | The toolchain image: sign in to the registry, reclaim runner disk, resolve or build the image, start it | Host, through the composite actions in [`.github/actions/`](../.github/actions/) |
| [`submodules.py`](submodules.py) | The pinned conformance submodules: the cache name their pins make, and a checkout that retries a failed clone | Host, after each checkout that needs them |
| [`evidence.py`](evidence.py) | The record a run leaves: commit, pins, host, each gate's exit and duration | Imported by `gates.py` |
| [`require_main_check.py`](require_main_check.py) | Whether a commit is on `main` with a successful full `check` run, and with `--tip` whether it is still `main`'s tip | Host, pages and release jobs, and the release tag front |
| [`github_release.py`](github_release.py) | The GitHub release: the tree's, a tag's, or the newest release's version, then assemble the archives, verify attestations, fill the draft, publish | Host, release, publish, and validate-release jobs |
| [`release_build.py`](release_build.py) | One release host's archives built on the runner: the browser compiler, the C SDK and product archives, the browser archives, the browser proof of the stored archives, and the digest every job holds stored archives to | Host, every release job that builds or reads the stored archives |
| [`release_signature.py`](release_signature.py) | Verifies the signed tag's name and direct commit against an administrator's public GitHub SSH signing keys | Imported by the release front and workflows |
| [`release_version.py`](release_version.py) | The release version format every release program accepts: 0.x.y, tagged v0.x.y | Imported |
| [`release_notes.py`](release_notes.py) | The release page, from the assembled facts and the changelog | Host, release job |
| [`registry.py`](registry.py) | The image registry's host, and the bounded retry for a refused sign-in, pull, or push | Imported by `image.py` and `release_image.py` |
| [`release_image.py`](release_image.py) | The Rooms image: each platform's exact image built from the verified product and exercised, then published with the versioned index and the bill of materials its scan job reported | Host, image, scan and release jobs |
| [`crate_publish.py`](crate_publish.py) | The crate publication: publish the release's version unless crates.io holds it | Host, publish job |
| [`racket_catalog.py`](racket_catalog.py) | The Racket catalog entry: point it at the release's binding archive and wait until the catalog has read it | Host, publish job |
| [`sarif.py`](sarif.py) | The workflow audit's verdict, read from zizmor's SARIF report | Host, `workflows` job |
| [`browser_history.py`](browser_history.py) | An export of recent `dev` browser runs for the replay below | By hand |
| [`replay.py`](replay.py) | A simulation of browser job order over that export | By hand |
| [`jev.py`](jev.py) | Optional relevance scores for the replay, cached on disk | Imported by `replay.py` |
| [`tools/run-with-timeout.py`](../tools/run-with-timeout.py) | The deadline every gate runs under | Both |
| [`workflows.py`](workflows.py) | The workflow files as mappings, the Actions predicates they select by, and a loader for the programs `import` cannot reach, for the tests | Imported |
| [`pyproject.toml`](pyproject.toml) | The tests' one dependency, PyYAML, which [`uv.lock`](uv.lock) pins | `uv run --project ci --locked` |

## Running a phase

To reproduce a phase in order from the repository root, run
`.agents/skills/work/bin/glowcap-dev python3 ci/gates.py run <phase>`.

Each program's test sits beside it as `<name>_test.py`, a workflow's test is
named after the workflow, and `zig build infrastructure-check` runs them all
through `uv run --project ci --locked`.
