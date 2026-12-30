---
type: static
description: Landing changes on dev as signed commits, the workflow that fast-forwards main to each checked one, where each release and the website are published, and release protection.
sources:
  - resource: /.github/workflows/check.yml
  - resource: /.github/workflows/pages.yml
  - resource: /.github/workflows/promote.yml
  - resource: /.github/workflows/release.yml
  - resource: /.github/workflows/release-host.yml
  - resource: /.github/workflows/publish.yml
  - resource: /.github/workflows/validate-release.yml
  - resource: /.github/workflows/scorecard.yml
  - resource: /.github/workflows/repository-policy.yml
  - resource: /.github/zizmor.yml
  - resource: /.github/repository-policy.json
  - resource: /ci/github_release.py
  - resource: /tools/release-tag.py
  - resource: /tools/release-publishers.py
  - resource: /tools/repository-policy.py
  - resource: /tools/check/publication-integration-test.sh
  - resource: /tools/release_tag_test.py
  - resource: /tools/gen/set_version.py
  - resource: /ci/require_main_check.py
  - resource: /.github/rulesets/
  - resource: /tools/deps/fetch-mbedtls.sh
  - resource: /site/zine.ziggy
  - resource: /tools/build/site.zig
---

# Maintaining glowcap

Every change lands on `dev`, the default branch, either as a squash-merged
pull request or as a worktree branch through the integrator. `main`, the
publication branch, is the newest `dev` commit whose full check passed, and a
workflow moves it. A release is a maintainer-signed tag on `main`.
[ADR-0073](decisions/adr/ADR-0073-hosted-landing-and-promotion.md) records
the choice.

## Release status

glowcap publishes Apache-2.0 alpha releases. APIs, ABIs, and storage formats
can change in a minor or patch release before 1.0. Each release's changelog
must identify breaking changes and the action a user needs to take, including
any required state reset. Users should pin a release or commit and back up
stored data before upgrading. A reset is an explicit operator action.

Release publication accepts only `0.x.y` versions and marks each GitHub
release as a prerelease, without assigning it the latest stable release
label. A stable release requires a deliberate change to this policy and its
workflow checks.

Registry identities live in
[binding packaging](../bindings/PACKAGING.md#package-ownership), and
[releasing a version](#releasing-a-version) is the procedure.

## Where glowcap is published

| What | Served from | Published by | When |
| --- | --- | --- | --- |
| Website and Zig API reference | [glowcap.org](https://glowcap.org/), GitHub Pages with the domain set in the repository's Pages settings | The [pages workflow](../.github/workflows/pages.yml) | Each time `main` moves to a checked commit, or on demand |
| Installer | `https://glowcap.org/install.sh`, a static asset of the website | The pages workflow, from `site/assets/install.sh` | With the website |
| Rooms page | `https://glowcap.org/rooms/app/`, static files beside the website | The pages workflow, exported into the site's assets by `zig build site-rooms-page` | With the website |
| ocapnviz | `https://glowcap.org/ocapnviz/`, static files beside the website | The pages workflow, built into the site's assets by `zig build site-ocapnviz-page` | With the website |
| Home page video | A release of [glowcap-site-media](https://github.com/glowcap-org/glowcap-site-media), copied into the website | The maintainer, with `zig build site-video-publish` after approving a local `zig build site-video` render, then the pages workflow, which fetches the render `site/video/published.json` pins | When a change that updates the pin reaches `main` |
| Archives, C SDK, checksums, and provenance | [GitHub Releases](https://github.com/glowcap-org/glowcap/releases) | The [release workflow](../.github/workflows/release.yml) | At each signed `v*` tag |
| Rooms container image | `ghcr.io/glowcap-org/glowcap-rooms` | The release workflow, by digest | At each signed `v*` tag |
| Rust crate, Python wheel, and JSR packages | crates.io, PyPI, and JSR | The [publish workflow](../.github/workflows/publish.yml), after the maintainer approves each registry | When the release becomes public |
| Racket package | The Racket package catalog, pointing at the release's binding ZIP | The publish workflow, with the catalog account its `racket` environment holds, after the maintainer approves | When the release becomes public |
| Repository docs and READMEs | GitHub, read at `main` | Promotion to `main` | Each time `main` moves |

The Rooms page and the Rooms server are published apart: the page from `main`
with the website, the server from a release. A change to the routes between
them lands in a release before `main` publishes the page that needs it, so the
published page never asks a released server for what it cannot answer.

Website pages link repository docs at `blob/main`, so both show the same
commit once the pages workflow finishes.

## Publishing the website

The website source is `site/`: SuperMD pages in `site/content/`, layouts,
and assets, rendered by [Zine](https://zine-ssg.io/). `zig build site` renders
them into `zig-out/site/`, adds the autodoc for the public `glowcap` module
under `reference/api/`, and validates the output. The code tabs come from
`site/examples/` through `gen-site-examples`. The performance
figures are committed snapshots that change only when someone runs
`zig build bench-site-report` and lands the result
([benchmark index](../bench/README.md)).

Locally, `zig build site-serve` previews the site with the Rooms page at
`/rooms/app/`, and
`zig build site-render-check` renders every built page at four widths in the
pinned Chromium.

The pages workflow runs when `main` moves, builds the site in the
devcontainer, and deploys `zig-out/site/` to GitHub Pages. It refuses to
deploy if `main` moved during the build. A change to the site reaches
glowcap.org only through `dev`, promotion, and that run.

## Integrating locally

When hosted review is unavailable, review the local diff and run the checks
for the changed area before integrating. Record the commands, results, and
untested paths in the handoff. Local results do not establish that hosted
checks or branch protection work.

Commit the reviewed change on its worktree branch. From that clean worktree,
synchronize with the shared branches using the worktree integrator.
Synchronization can change the diff. Review it and rerun affected checks if
it does, then integrate.

The integrator advances local `dev` without checking it out or moving another
worktree. It makes one commit from the branch's tree and signs it with the
maintainer's SSH key, verified against the allowed-signers file, so every
commit on `dev` carries the maintainer's signature even when an agent wrote
the draft commits. Without a reachable key it refuses and moves nothing. An
evidence note on the branch commit moves onto the signed one.

With authorization to publish accepted changes, run:

```sh
git push origin refs/heads/dev:refs/heads/dev
```

A rejected push needs reconciliation through the synchronization procedure
below. Never force `dev`. The push starts full validation, and its success
promotes the commit to `main` and the site. Only a tag creates a release.

## Reviewing a contribution

Establish the problem and the behavior the patch changes. Read its tests and
run the focused check for the affected area. Check protocol claims against
their outside authority. Inspect executable changes to CI, dependencies,
permissions, and release tooling before approving a fork workflow to run.

Request changes for correctness, security, necessary coverage, or a documented
constraint. Explain why and mark optional suggestions. Keep unrelated cleanup
separate. Close out-of-scope work with a reason.

Accept a pull request with **Squash and merge**, pinned to the head you
reviewed so a later push cannot land unreviewed:

```sh
gh pr merge "${number:?}" --squash --match-head-commit "${reviewed:?}"
```

GitHub signs the squash commit and keeps the contributor as its author, so
`dev` takes one signed commit per change and the pull request closes as
merged. Fix a contribution's last details on its branch before merging, not in
a follow-up commit.

### Finishing a partially merged stack

When the bottom of a stack lands, GitHub can rewrite the remaining
branches. Check which pull requests are still open before retrying a
merge. From a clean checkout of the stack tip, run

```sh
gh stack view --short
git fetch origin
git rev-list --left-right --count origin/dev...@{upstream}
```

The first count tells you how many commits on `dev` the remote tip lacks.
If it is nonzero, run `gh stack rebase`, review the result and publish the
branches together with `gh stack push`. If it is zero, the tip already
contains `dev`. Check each pull request's base against the branch below
it. GitHub can still be computing whether the branches merge cleanly.

Before merging the rest, match the [full validation run](../ci/README.md#how-a-run-is-built)
to the new tip. Rerunning a check from before the squash tests the old
revision. Use `gh stack merge --squash` in an interactive terminal and
confirm the last pull request to include.

## Synchronizing hosted and local work

`main` moves only by fast-forward from a commit on `dev`, and it moves on
GitHub, so local `main` falls behind until the next fetch. The hosted and local
copies of both branches also drift when a push is interrupted or a second
machine integrates. Adopt the hosted tips before resuming local integration:
in the integration repository, ensure neither `main` nor `dev` is checked out
in any worktree, then run:

```sh
git fetch --atomic origin refs/heads/main:refs/heads/main refs/heads/dev:refs/heads/dev
```

This fetch requires fast-forward updates and changes both refs together or
neither. It refuses a checked-out target, so when the primary checkout holds
`main`, fetch `dev` alone that way and fast-forward `main` in its checkout
with `git merge --ff-only origin/main` after a plain fetch. If a push or
fetch refuses divergent history, preserve both tips and reconcile them on a
separate branch with the affected checks. Never force either shared branch to make synchronization
pass. Each clean worktree then synchronizes its own branch with the refreshed
shared tips before integrating, and nobody rebases a branch someone is editing.

`zig build infrastructure-check` exercises this procedure in disposable
repositories, including divergent and checked-out branches.

## Promoting to main

`main` is a fast-forward of `dev`, so the commit the checks ran on is the
commit that publishes: the same hash, signature, and evidence note. A run in
progress finishes when a newer push
arrives, and the newest waiting push runs next, so `main` trails `dev` by at
most two runs however often `dev` moves.

When a push run on `dev` succeeds, the
[promote workflow](../.github/workflows/promote.yml) fast-forwards `main` to
its commit as the [promotion app](#promotion-app), and that push deploys the
site. A rerun of an older run finds `main`
past its commit and moves nothing. The main ruleset judges that move like any
push: it accepts only a fast-forward of signed commits whose `gates` and
`macos-runtime` checks passed, with no bypass.

GitHub does not count a manually started run toward the ruleset, and only a
push run starts promotion. Retry a failed job in the push run with
`gh run rerun <run-id> --failed`, and its success promotes the commit.

Pages deploys `main`, and a tagged release publishes its tagged commit. Both
first run `ci/require_main_check.py`. It requires the commit to be on
`main` and to have a successful `check.yml` run, either the push run on `dev`
or a manual full check. Both `gates` and `macos-runtime` must complete
successfully in the same run attempt. The long fuzz search alone does not
authorize publication. GitHub can list a finished run seconds after promote
moves `main`, so until one of these runs is listed, the check reads again for
up to 45 seconds before it refuses.

If a commit on `main` has no such run, start full validation explicitly:

```sh
gh workflow run check.yml --ref main -f suite=check
```

Once both required jobs pass, run `gh workflow run pages.yml --ref main` to
deploy. Rerun a refused release with `gh run rerun <run-id>` when its workflow
needs no correction. Reruns use the tagged workflow, including its defects.
A manual `check` defaults to full validation. Select `suite=fuzz` for the
separate long fuzz search.

The `glowcap.org` domain is set in the repository's Pages settings, because a
Pages deployment from Actions ignores a `CNAME` file in its artifact. The DNS
records live with the domain's DNS host and the domain verification in the
maintainer's GitHub account settings.

Each `ci/gates.py` run writes an evidence record of what ran, on what, and how
each gate ended ([`ci/evidence.py`](../ci/evidence.py)). A full local run
writes `zig-out/evidence/<commit>.json` and, on a clean checkout, attaches a
Git note under `refs/notes/evidence`. A phase run writes
`zig-out/evidence/<phase>/<commit>.json` without attaching a note. CI uploads
these records as `evidence-<commit>-<phase>-<attempt>` artifacts on success and
failure.
To publish notes from a full local run, use
`git push origin refs/notes/evidence`.

## Releasing a version

A release is a maintainer-signed `v<version>` tag on `main`. Its commit is the
one source of that version's archives, container images, and language
packages ([ADR-0075](decisions/adr/ADR-0075-release-publication-at-the-tag.md)).
A published version is never replaced: a defect found after the tag takes the
next patch version, and the repository's immutable-releases setting holds every
published release and its assets as they were.

Each change lands with its entry under `Unreleased` in `CHANGELOG.md`. The
release itself is two commands and two workflows.

1. Run `zig build set-version -Dversion=<version>`. It moves every stated
   version and generated mirror in one diff
   ([`set_version.py`](../tools/gen/set_version.py) names each file) and dates
   the `Unreleased` entries as the version's changelog section.
   `source-check` and the locked builds refuse a tree where one disagrees.
   Land the bump on `dev` and let promotion move `main`.
2. Run `tools/release-tag.py <version>` on the host with the signing key.
   The helper requires a validated `main` commit that states the version and
   carries its changelog section. It signs `v<version>` there if the tag is
   absent on origin, reusing the local annotation after a failed push.

   Before pushing, the helper verifies the signed name and commit against
   the authenticated administrator’s GitHub signing keys. Use the account’s
   ID-based address (`ID+USERNAME@users.noreply.github.com`) or grant `gh`
   access to read its verified email addresses.

   If verification fails, inspect the local annotation with
   `git show v<version>`. After correcting the tagger email or signing key,
   remove the local tag with `git tag -d v<version>` and rerun the helper.
3. The [release workflow](../.github/workflows/release.yml) verifies the SSH
   signature against the tagger’s registered signing keys and checks that the
   account administers the repository. The signed name must match the pushed
   tag and point directly to the checked-out commit. Before building, the
   workflow verifies that commit passed validation on `main` and contains the
   version’s changelog section.

   Each host stores its archives as soon as they are built and reports their
   digest. A job that builds nothing attests the build provenance of the
   stored archives, so the signing permission never runs beside a compiler or
   a dependency's build script. A job with no signing permission proves the
   stored browser archives, and each Linux host proves the Rooms image from
   its exact product archive.

   Any job of a run can store or replace an artifact, so no job trusts
   stored bytes by their name. Each host runs as its own call of the
   [host workflow](../.github/workflows/release-host.yml), so no other
   host's job can write the digests it reports. Every job that reads an
   archive or image checks its bytes against that digest first.

   A job with read permission alone runs the scanner that writes the
   image's software bill of materials, and reports that file's digest. One
   job then checks that file, publishes the image by digest with its
   provenance, and attests the bill of materials to the platform image the
   scanner read. It runs no action from outside GitHub's own. It signs
   a record of every prepared file and
   fills a draft release only from files that record names. The draft
   becomes public only when it holds every asset and its provenance bundle
   ([`github_release.py`](../ci/github_release.py)). The public release
   dispatches the
   [publish workflow](../.github/workflows/publish.yml) at the tag.
4. The publish workflow checks out the tag and verifies the public release.
   It uploads the crate, the wheel, and the JSR packages as each registry's
   trusted publisher, and points the Racket catalog's `glowcap` entry at the
   release's binding ZIP with the catalog account its `racket` environment
   holds. Then it installs every published package in a fresh consumer that
   downloads the release's C SDK. Each registry job waits for the
   maintainer's approval in its environment.

   A job that holds a registry's publishing identity uploads and runs
   nothing else from outside the repository. The wheel is built by a job
   with read permission alone, with the build backend `uv.lock` names by
   hash, and the upload job checks the files against the digest that job
   reported. The crate's build scripts run in a job with read permission
   alone, and the upload job sends the package without building it. Each
   consumer install is its own job with read permission alone.

A failed job is re-run from the run's page with **Re-run failed jobs**. The
release job resumes its own draft, skips an image tag it already pushed, and
refuses a published release or another run's draft. A registry outage is
finished the same way, or by dispatching the publish workflow again at the
tag, because every registry step skips a version its registry already holds:

```sh
gh workflow run publish.yml --ref v0.1.1
```

The Racket catalog has one entry across releases. The publisher serializes
catalog jobs and checks the highest published `0.x.y` version when each job starts. An
older run skips the catalog update and catalog install. For a rerun from a
tag that predates this guard, decline its Racket environment approval if a
newer release is public.

To rehearse the archive builds and Linux image proofs before choosing a version,
run `gh workflow run release.yml --ref dev`. Changes can stay under
`Unreleased`. Use the current `dev` branch for this command. GitHub runs the
workflow stored at the selected ref, and an older tag can still contain a
workflow that publishes on manual dispatch.

The [validation workflow](../.github/workflows/validate-release.yml) runs
weekly and on demand. It installs the newest release through the site's installer on
each Linux host, and on macOS too when run by hand. It also installs every
published package from its registry.

Every archive, the checksum file, and the image carry a build provenance
attestation signed by the release workflow. The release page shows the
verification commands. Each names that workflow at the release's tag,
because other workflows in the repository can also sign. The one for an
archive is:

```sh
gh attestation verify --repo glowcap-org/glowcap <archive> \
  --cert-identity https://github.com/glowcap-org/glowcap/.github/workflows/release.yml@refs/tags/<tag>
```

### Registry publishers

PyPI, crates.io, and JSR trust `publish.yml` in this repository through an
OpenID Connect binding that names the workflow file and a GitHub environment.
The Racket catalog has no such binding or token, so the `racket` environment
holds the catalog account's email and password as secrets. The environments
`pypi`, `crates-io`, `jsr`, and `racket` hold the maintainer as a required
reviewer, so each publication waits for approval, and a deployment branch
policy admits `v*` tags, so the dispatch at the tag can enter them.

`tools/release-publishers.py` is the one command for this setup. It verifies
each registry against what the registry and GitHub answer, and creates or
repairs the environments itself. For a step only a person can take in a
browser it prints the page and the exact values, opens the page, and verifies
again once the step is confirmed. `--check` verifies without prompts or
effects, so a script can run it. The names it enters come from the tree.

| Registry | What a person does once |
| --- | --- |
| PyPI | Registers a pending trusted publisher for the project. It becomes the project's publisher at the first upload, and the command reports it as waiting until then. |
| crates.io | Verifies the account's email address, which crates.io requires before any upload. Publishes the crate's first version, because a trusted publisher binds to an existing crate, and then adds the trusted publisher. |
| JSR | Creates each workspace package in the `@glowcap` scope and links it to this repository. In the scope's settings, turns off the option that requires the user who triggered the workflow to be a scope member, because the release workflow dispatches the publication as `github-actions[bot]`. |
| Racket catalog | Creates the account that owns the `glowcap` entry and enters its email and password. The command stores them as the `RACKET_CATALOG_EMAIL` and `RACKET_CATALOG_PASSWORD` secrets of the `racket` environment. When the entry lags the newest release, the command offers to dispatch `publish.yml` at that release. |

## Promotion app

The promote workflow acts as an organization-owned GitHub App, because a
workflow's own token may not move a branch across commits that change workflow
files. It is installed on this repository alone. Promotion uses its Contents
and Workflows permissions, and the
[repository policy workflow](../.github/workflows/repository-policy.yml) its
read-only Administration and Code scanning alerts permissions. Its client ID
is the `PROMOTE_APP_CLIENT_ID` variable and its private key the
`PROMOTE_APP_PRIVATE_KEY` secret. Until both exist, promotion fails at its
first step and `main` stays where it was.

1. Under the organization's **Settings**, **Developer settings**, **GitHub
   Apps**, choose **New GitHub App**. Name it `glowcap-promote`, set the
   homepage to `https://glowcap.org`, clear **Active** under webhooks, set the
   Contents and Workflows repository permissions to **Read and write**, the
   Administration and Code scanning alerts permissions to **Read-only**, and
   allow installation only on this account.
2. Copy the client ID, generate a private key, and install the app on
   `glowcap-org/glowcap` only.
3. In the glowcap repository's **Settings**, open **Secrets and variables**,
   then **Actions**. Select **Variables** and choose **New repository variable**
   under **Repository variables**. Name it `PROMOTE_APP_CLIENT_ID` and use the
   app's client ID as its value.
4. Select **Secrets** and choose **New repository secret** under **Repository
   secrets**. Name it `PROMOTE_APP_PRIVATE_KEY` and paste the entire downloaded
   `.pem` file as its value. Delete the downloaded key after saving it.

The CLI equivalent is:

```sh
gh variable set PROMOTE_APP_CLIENT_ID -R glowcap-org/glowcap --body "${client_id:?}"
gh secret set PROMOTE_APP_PRIVATE_KEY -R glowcap-org/glowcap < "${key_file:?}"
```

Rerun a refused promotion with `gh run rerun <run-id>`. To rotate the key,
generate a new one, store it the same way, then delete its predecessor in the
app's settings. An installed app gains a permission under its own settings, and
the organization then accepts the change under **Installed GitHub Apps**.

## Repository protection

The repository's settings and rulesets are data in this tree, and one command
holds GitHub to them.
[`repository-policy.json`](../.github/repository-policy.json) states the
settings. Its Actions policy requires every action to be pinned to a commit,
gives workflows a read-only token, and forbids them from approving pull
requests. A workflow run from an outside contributor's
fork waits for the maintainer's approval, who reads its workflow changes
first. The [main ruleset](../.github/rulesets/main.json),
[dev ruleset](../.github/rulesets/dev.json),
[release tag ruleset](../.github/rulesets/tags.json), and
[tag immutability ruleset](../.github/rulesets/tag-immutability.json) sit
beside it.

`tools/repository-policy.py` reports every difference between GitHub and
these files, and `--apply` makes GitHub match, creating a missing ruleset and
updating a changed one. A ruleset on GitHub that no file describes is reported
and left for a person to review. GitHub shows a ruleset's bypass actors and
the merge settings only to an administrator, so the weekly workflow run below
reports those as unchecked and compares everything else, while the
maintainer's own `--apply` run reads and writes them all. Change a setting in
its file, run the command with `--apply`, and land the file in the same
change.

Both branches take only signed commits in a linear history, and neither can be
force-pushed or deleted. `main` also requires the `gates` and `macos-runtime`
checks to have passed on the pushed commit. Only the repository's
administrator can create a `v*` tag. A pushed tag names a signed commit and
can neither move nor be deleted, and that ruleset has no bypass, so the
maintainer's own push answers to it. Register the release key as an SSH
signing key on the administrator's GitHub account before creating a release tag.

Every commit on a pull-request branch needs a verified signature, including
commits that will be squashed.

For a GitHub-signed PR update, call `createCommitOnBranch` through
`gh api graphql`. Supply the staged file changes and the
PR's current head as `expectedHeadOid`. That head must be the parent of the
local commit. The call writes each file whole, so a change staged on an older
commit returns every file it names to that older version. Before advancing
the local branch, check that GitHub verified the signature and that the
commit's tree matches `git write-tree`.

For a locally signed commit, use `git commit -S` and `git verify-commit`
before pushing.
GitHub also signs the squash commit it creates. The administrator's
pull-request bypass does not apply to pushes or to `main`.

Four checks watch the posture without being asked. The `workflows` job of
the check workflow audits every workflow and action file with
[zizmor](https://docs.zizmor.sh) on each push to `dev` and pull request, and
`.github/zizmor.yml` records a finding a design answers with its reason. The
`dependencies` job reviews every pull request's dependency changes against the
advisory database and fails on a known vulnerability at any severity.

The
[scorecard workflow](../.github/workflows/scorecard.yml) publishes the
[OpenSSF Scorecard](https://scorecard.dev/viewer/?uri=github.com/glowcap-org/glowcap)
weekly and sends each finding to code scanning, where GitHub's own code
scanning, secret scanning, and Dependabot alerts also arrive. An advisory that
does not reach glowcap is recorded with its reason in an `osv-scanner.toml`
beside the lockfile. The
[repository policy workflow](../.github/workflows/repository-policy.yml) runs
`tools/repository-policy.py` weekly and on every change to the policy files,
with the [promotion app](#promotion-app)'s token, and fails on any drift,
which the maintainer's `--apply` resolves.

Run the zizmor audit locally with `uvx zizmor .`.

## Relay TLS maintenance

The optional `wss` carrier compiles a private, minimal Mbed TLS release.
[`tools/deps/fetch-mbedtls.sh`](../tools/deps/fetch-mbedtls.sh) is the single
version, release URL, archive-size ceiling, and SHA-256 authority. Updating it
is a security-sensitive dependency change:

1. Select an upstream-supported official release and read its security and
   migration notes, including the bundled TF-PSA-Crypto version.
2. Update the version and archive digest together, then review the extracted
   directory allowlist, the compiled source inventory in
   `tools/build/mbedtls.zig`, and both minimal configuration headers under
   `src/net/tls/` for newly required or newly reachable code.
3. Run `zig build mbedtls-build` and `zig build check`, then run the static
   and shared packaging checks on every supported platform. The
   TLS check must retain exact success, hostname, CA, expiry, alert, malformed
   record, truncation, close-notify, and symbol-isolation evidence.
4. Update `LICENSE-THIRD-PARTY`, build-step documentation, and the public pin
   description in the same change. Never silently float the release or accept
   an unverified archive.

The committed localhost certificate chain is test-only. The TLS check
verifies its authority and fails when the leaf nears expiry.
Renew the entire root and leaf together into a new directory with
`tools/check/generate-relay-tls-fixture.sh`, inspect the subjects, SAN,
validity, and private-key diff, then replace the three files under
`test/net/fixtures/` in one reviewed commit. Generate a fresh root key each
time, and use these keys only in tests. Never weaken the expiry check to buy
time.
