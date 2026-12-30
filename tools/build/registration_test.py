"""What a build step lists by hand is everything there is to run.

Reads the Racket sources and the Docker host proof beside the Zig registrars
that name them. It runs no build and no proof.
"""

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text()


class Registration(unittest.TestCase):
    def test_every_racket_test_submodule_is_registered(self):
        registrars = "".join(path.read_text() for path in (ROOT / "tools/build").rglob("*.zig"))
        sources = subprocess.check_output(["git", "ls-files", "-z", "--", "*.rkt"], cwd=ROOT, text=True, timeout=30)
        tested = [
            path for path in sources.split("\0") if path and re.search(r"^\(module\+ test\b", read(path), re.MULTILINE)
        ]
        self.assertGreater(len(tested), 20)
        self.assertEqual([path for path in tested if f'"{path}"' not in registrars], [])

    def test_every_docker_host_scenario_is_registered(self):
        modes = re.search(r"    modes = \((.*?)\n    \)", read("tools/check/glowcap_host.py"), re.DOTALL)
        assert modes is not None, "the script names its modes"
        scenarios = re.findall(r'"(--[a-z-]+)"', modes[1])
        self.assertGreater(len(scenarios), 10)
        registrar = read("tools/build/rooms/browser_front.zig")
        self.assertEqual([mode for mode in scenarios if f'"{mode}"' not in registrar], [])


if __name__ == "__main__":
    unittest.main()
