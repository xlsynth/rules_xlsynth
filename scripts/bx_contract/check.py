# SPDX-License-Identifier: Apache-2.0
"""Exercise the downstream RTL target inside the offline test image."""

import hashlib
import json
from pathlib import Path
import subprocess
import unittest


def actions():
    # Bazel writes consecutive, pretty-printed JSON objects.
    text = Path("actions.json").read_text()
    decoder = json.JSONDecoder()
    i = 0
    while i < len(text):
        if text[i].isspace():
            i += 1
        else:
            action, i = decoder.raw_decode(text, i)
            yield action


class CheckedBuild(unittest.TestCase):
    def bazel(self, command, *args, error=None):
        print("bazel", command, *args, flush=True)
        result = subprocess.run(
            [
                "bazel",
                "--ignore_all_rc_files",
                command,
                "--registry=file:///opt/registry",
                "--repository_cache=/opt/downloads",
                "--repository_disable_download",
                "--disk_cache=/tmp/action-cache",
                # Avoid caching a second copy of the entire Lean distribution.
                "--modify_execution_info=^XlsynthLeanInstallation$=+no-cache",
                "--execution_log_json_file=actions.json",
                *args,
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if error is None:
            self.assertEqual(result.returncode, 0, result.stdout)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn(error, result.stdout)
        return result.stdout

    def test_checked_rtl(self):
        self.bazel("build", "//:interface")
        interface = Path("bazel-bin/interface/Interface.lean")
        self.assertIn("namespace Interface", interface.read_text())

        output = self.bazel("build", "//:rtl")
        self.assertIn("Verified Proof.satisfies for 'delay'", output)
        self.assertIn("module caller", Path("bazel-bin/rtl.sv").read_text())
        checked = Path("bazel-bin/checked.block.ir")
        contents = checked.read_bytes()
        cold = {action["mnemonic"]: action for action in actions()}
        proof = cold["BxVerifyLink"]
        self.assertFalse(proof["cacheHit"])
        (package,) = proof["actualOutputs"]
        self.assertEqual(package["digest"]["hash"], hashlib.sha256(contents).hexdigest())
        emit = cold["BlockIrToSv"]
        self.assertIn("./" + package["path"], emit["commandArgs"])
        self.assertIn(package, emit["inputs"])
        print("Lean checked Proof.satisfies. RTL consumed", package["digest"]["hash"])

        self.bazel("build", "//:rtl")
        self.assertEqual(list(actions()), [])
        checked.unlink()
        self.bazel("build", "//:rtl", "//:checked")
        (restored,) = actions()
        self.assertEqual(restored["mnemonic"], "BxVerifyLink")
        self.assertTrue(restored["cacheHit"])
        self.assertEqual(checked.read_bytes(), contents)
        print("Bazel restored identical IR from the disk cache.")
        self.bazel("test", "//:checked_package_test", "--test_output=errors")

        # Start each mutation from the same successful build with a warm cache.
        for name, before, after in [
            ("spec/Delay/Expected.lean", ":= 0", ":= 1"),
            ("proof/Delay/Correct.lean", "· rfl", "· exact False.elim"),
            ("delay.bx", "u8:0", "u8:1"),
        ]:
            with self.subTest(name=name):
                path = Path(name)
                original = path.read_text()
                self.assertIn(before, original)
                path.write_text(original.replace(before, after))
                try:
                    print("Checking that a change to", name, "blocks RTL")
                    failure = self.bazel("build", "//:rtl", error="Correct.lean:")
                    self.assertRegex(failure, r"Correct\.lean:\d+:\d+: error")
                    self.assertFalse(checked.exists())
                    self.assertNotIn("BlockIrToSv", [a["mnemonic"] for a in actions()])
                finally:
                    path.write_text(original)
                self.bazel("build", "//:rtl")

        for root in ["/tmp", "../../outside"]:
            self.bazel(
                "build",
                "//:rtl",
                "--@rules_xlsynth//config:dslx_path=" + root,
                error="BX contract imports must stay inside the declared source tree",
            )


if __name__ == "__main__":
    unittest.main()
