#!/usr/bin/env python3
"""The CloudKit stand-ins in Sources/Core/SpliceKitCloudKitOffline.m.

A re-signed Final Cut Pro has no iCloud entitlement, and CloudKit kills such a process
(SIGTRAP) the moment it asks for a container. Final Cut Pro 13 does that at launch
(PMLCloudContent's cloud content library), so the patched copy crashed on every start.
tests/objc/cloudkit_offline_test.m is built against the real source file, signed ad
hoc like the patched app, and checks that the container, database, account and
operation calls Final Cut Pro makes are answered offline instead of crashing.
"""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
HARNESS = REPO_ROOT / "tests" / "objc" / "cloudkit_offline_test.m"
SOURCE = REPO_ROOT / "Sources" / "Core" / "SpliceKitCloudKitOffline.m"


class TestCloudKitOffline(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not shutil.which("clang"):
            raise unittest.SkipTest("clang is not installed")
        cls.tmp = tempfile.mkdtemp(prefix="splicekit-cloudkit-offline-test-")
        cls.binary = os.path.join(cls.tmp, "cloudkit_offline_test")
        cmd = ["clang", "-fobjc-arc", "-fmodules",
               "-fmodules-cache-path=" + os.path.join(cls.tmp, "modules"),
               "-I", str(SOURCE.parent), str(HARNESS), str(SOURCE),
               "-framework", "Foundation", "-framework", "CloudKit", "-framework", "Security",
               "-o", cls.binary]
        built = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
        if built.returncode != 0:
            raise AssertionError("building the test harness failed:\n" + built.stderr[-4000:])
        # Ad hoc, no entitlements: the state of the patched Final Cut Pro.
        subprocess.run(["codesign", "-f", "-s", "-", cls.binary], capture_output=True, timeout=60)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(getattr(cls, "tmp", ""), ignore_errors=True)

    def test_answers_offline_without_crashing(self):
        result = subprocess.run([self.binary, "check"], capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0,
                         "exit %d (133 = SIGTRAP from CloudKit)\n%s" % (result.returncode, result.stderr[-3000:]))
        self.assertEqual(result.stdout.strip(), "ok")


if __name__ == "__main__":
    unittest.main()
