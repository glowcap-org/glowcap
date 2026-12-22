"""Changed inputs and their consumers in the CI phase inventory.

These edges describe consumption. Build order and shell prerequisites do not
imply that changing an input requires every proof that waits for the build.
Unclassified paths use the full plan.
"""

from dataclasses import dataclass

from groups import GROUP_NAMES, GROUPS

SOURCE = "source"
ROOMS_PROCESS = "rooms-process"
SITE_CONTENT = "site-content"
UNCLASSIFIED = "unclassified"
ROOMS_BOT_GUIDES = ("docs/rooms/bot.md", "docs/rooms/external-agent.md")
ROOMS_PROCESS_TESTS = ("apps/rooms/rust/product/tests/bot_process", "apps/rooms/rust/product/tests/session_process")


@dataclass(frozen=True)
class InputDomain:
    name: str
    groups: tuple[str, ...] = ()
    phases: tuple[str, ...] = ()
    paths: tuple[str, ...] = ()
    directories: tuple[str, ...] = ()
    suffix: str = ""

    def matches(self, path: str) -> bool:
        return path in self.paths or (path.startswith(self.directories) and path.endswith(self.suffix))


# Specific consumers precede directory-wide rules. The Rooms tests read the
# bot guides to verify public rights, persisted failure names, and which
# failures the bot tries again.
DOMAINS = (
    InputDomain(
        ROOMS_PROCESS,
        phases=(ROOMS_PROCESS,),
        paths=(*ROOMS_BOT_GUIDES, *(stem + ".rs" for stem in ROOMS_PROCESS_TESTS)),
        directories=tuple(stem + "/" for stem in ROOMS_PROCESS_TESTS),
    ),
    # Infrastructure tests read the README and CLI page install commands and
    # the browser binding page's version. The site proofs still own the pages.
    InputDomain("install-guide", phases=("infrastructure",), paths=("README.md",)),
    InputDomain(
        "site-contracts",
        phases=(SITE_CONTENT, "infrastructure"),
        paths=("site/content/cli.smd", "site/content/bindings/browser.smd"),
    ),
    # Infrastructure tests open these files: the step catalogue (ci/groups_test.py),
    # the changelog (ci/release_notes_test.py) and the maintainer guide
    # (tools/gen/set_version_test.py). plan_test.py holds the list to the tests.
    InputDomain(
        "infrastructure-docs",
        phases=("infrastructure",),
        paths=("CHANGELOG.md", "docs/maintaining.md", "docs/build-steps.md", "docs/build-steps-apps.md"),
    ),
    InputDomain(SITE_CONTENT, phases=(SITE_CONTENT,), directories=("site/content/",), suffix=".smd"),
    InputDomain(
        SOURCE,
        paths=("AGENTS.md", "CONTRIBUTING.md", "ci/README.md"),
        directories=(".agents/", "bench/", "docs/"),
        suffix=".md",
    ),
    # The development baseline keeps infrastructure tests that consume product
    # and binding guides. Broader groups are reached by product code inputs.
    InputDomain("product-docs", directories=("apps/", "bindings/", "conformance/", "test/"), suffix=".md"),
    # Bend models are consumed by the verification kernel and the Loam
    # comparison. Infrastructure verifies reachability, including new books.
    InputDomain("proof-models", phases=("infrastructure", "bend-proofs"), directories=("test/",), suffix=".bend"),
    InputDomain("loam", ("browser",), directories=("src/loam/", "test/loam/")),
    InputDomain(
        "bindings", ("bindings", "interop", "transports"), directories=("bindings/python/", "bindings/racket/")
    ),
    InputDomain("conformance", ("interop", "transports"), directories=("conformance/",)),
    InputDomain("product", GROUP_NAMES, directories=("src/", "test/", "apps/", "bindings/")),
)
PHASE_GROUP = {phase: group.name for group in GROUPS for phase in group.phases}


def changed_domains(paths: list[str]) -> set[str]:
    return {input_domain(path) for path in paths}


def input_domain(path: str) -> str:
    if path.endswith("/fuzz_test.zig"):
        return UNCLASSIFIED
    return next((domain.name for domain in DOMAINS if domain.matches(path)), UNCLASSIFIED)
