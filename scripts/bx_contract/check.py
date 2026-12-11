# SPDX-License-Identifier: Apache-2.0
"""Exercise proof reuse and caller checks in a disposable Bazel workspace."""

from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
RULES = HERE.parents[1]
PACKAGE = Path("testdata/bx_contract")


def module_source(root):
    driver = os.environ.get("RULES_XLSYNTH_TEST_DRIVER")
    if not driver:
        return (HERE / "MODULE.bazel").read_text()

    # Test an exact local build before publishing its Git revision.
    xls = Path(os.environ["RULES_XLSYNTH_TEST_XLS_ROOT"]).resolve()
    lean = Path(os.environ["RULES_XLSYNTH_TEST_LEAN_ROOT"]).resolve()
    prefix = root / "lean"
    prefix.mkdir()
    (prefix / "4.34.1").symlink_to(lean, target_is_directory=True)
    return f"""module(name = "bx_contract_test")
bazel_dep(name = "rules_xlsynth", version = "0.0.0")
xls = use_extension("@rules_xlsynth//:extensions.bzl", "xls")
xls.toolchain(
    name = "checked_xls",
    artifact_source = "local_paths",
    local_driver_path = {json.dumps(str(Path(driver).resolve()))},
    local_tools_path = {json.dumps(str(xls))},
    local_dslx_stdlib_path = {json.dumps(str(xls / "xls/dslx/stdlib"))},
    local_libxls_path = {json.dumps(str(xls / "libxls.so"))},
    lean_version = "4.34.1",
    installed_lean_root_prefix = {json.dumps(str(prefix))},
)
use_repo(xls, "checked_xls_toolchain")
register_toolchains("@checked_xls_toolchain//:all")
"""


def actions(path):
    # Bazel writes consecutive, pretty-printed JSON objects.
    text = path.read_text()
    decoder = json.JSONDecoder()
    i = 0
    while i < len(text):
        if text[i].isspace():
            i += 1
        else:
            action, i = decoder.raw_decode(text, i)
            yield action


class CheckedBuild(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="bx-contract-")
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.workspace = root / "workspace"
        self.package = self.workspace / PACKAGE
        self.outputs = self.workspace / "bazel-bin" / PACKAGE
        shutil.copytree(
            RULES / PACKAGE, self.package,
            ignore=shutil.ignore_patterns("caller.bx", "second.bx", "delay.ir"),
        )
        (self.workspace / "MODULE.bazel").write_text(module_source(root))
        self.log = root / "actions.json"
        self.bazel = [
            os.environ.get("RULES_XLSYNTH_TEST_BAZEL", "bazel"),
            "--ignore_all_rc_files",
            *shlex.split(os.environ.get("RULES_XLSYNTH_TEST_BAZEL_STARTUP_OPTIONS", "")),
            "--output_base=" + str(root / "base"),
        ]
        self.addCleanup(subprocess.run, self.bazel + ["shutdown"], cwd=self.workspace)
        self.flags = [
            "-c", "opt",
            "--override_module=rules_xlsynth=" + str(RULES),
            "--disk_cache=" + str(root / "cache"),
            # Avoid caching a second copy of the entire Lean distribution.
            "--modify_execution_info=^XlsynthLeanInstallation$=+no-cache",
            "--execution_log_json_file=" + str(self.log),
            *shlex.split(os.environ.get("RULES_XLSYNTH_TEST_BAZEL_FLAGS", "")),
        ]

    def build(self, *targets, error=None, imports=str(PACKAGE / "shadow")):
        print("Building", *targets, flush=True)
        self.log.unlink(missing_ok=True)
        result = subprocess.run(
            self.bazel + ["build"] + self.flags + [
                "--@rules_xlsynth//config:dslx_path=" + imports,
                *[f"//{PACKAGE}:{target}" for target in targets],
            ],
            cwd=self.workspace, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        if error is None:
            self.assertEqual(result.returncode, 0, result.stdout)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn(error, result.stdout)
        self.spawns = list(actions(self.log)) if self.log.exists() else []
        return result.stdout

    def ran(self, mnemonic):
        return [a for a in self.spawns if a["mnemonic"] == mnemonic]

    @contextmanager
    def changed(self, name, before, after):
        path = self.package / name
        original = path.read_text()
        self.assertEqual(original.count(before), 1, name)
        path.write_text(original.replace(before, after))
        try:
            yield
        finally:
            path.write_text(original)

    def test_checked_rtl(self):
        # Neither the implementation nor a caller exists yet.
        self.build("interface")
        interface = self.outputs / "interface/Interface.lean"
        self.assertIn("namespace Interface", interface.read_text())

        shutil.copyfile(RULES / PACKAGE / "delay.ir", self.package / "delay.ir")
        self.build("verified_delay")
        proof, = self.ran("BxVerifyIr")
        self.assertFalse(proof["cacheHit"])
        contract, = proof["actualOutputs"]
        certificate = self.outputs / "verified_delay.contract"
        contents = certificate.read_bytes()
        self.assertEqual(contract["digest"]["hash"], hashlib.sha256(contents).hexdigest())
        candidate, = [f for f in proof["inputs"] if f["path"] == str(PACKAGE / "delay.ir")]

        for name in ("caller.bx", "second.bx"):
            shutil.copyfile(RULES / PACKAGE / name, self.package / name)
        self.build("rtl", "second_rtl")
        self.assertFalse(self.ran("BxVerifyIr"))
        self.assertEqual(len(self.ran("BxVerifiedLink")), 2)
        for top, linked, rtl in [
            ("caller", "checked.block.ir", "rtl.sv"),
            ("second", "second_checked.block.ir", "second_rtl.sv"),
        ]:
            link, = [
                a for a in self.ran("BxVerifiedLink")
                if a["actualOutputs"][0]["path"].endswith("/" + linked)
            ]
            self.assertIn(candidate, link["inputs"])
            self.assertIn(contract, link["inputs"])
            package, = link["actualOutputs"]
            emit, = [a for a in self.ran("BlockIrToSv") if package in a["inputs"]]
            self.assertIn("./" + package["path"], emit["commandArgs"])
            self.assertIn("--top=" + top, emit["commandArgs"])
            self.assertIn("module " + top, (self.outputs / rtl).read_text())

        self.build("rtl", "second_rtl")
        self.assertEqual(self.spawns, [])
        certificate.unlink()
        self.build("verified_delay")
        restored, = self.ran("BxVerifyIr")
        self.assertTrue(restored["cacheHit"])
        self.assertEqual(certificate.read_bytes(), contents)

        self.build("ordinary")
        checked = (self.outputs / "checked.block.ir").read_bytes()
        self.assertEqual((self.outputs / "ordinary.block.ir").read_bytes(), checked)
        with self.changed("BUILD.bazel", 'ir = ":checked",', 'ir = ":ordinary",'):
            self.build("rtl", error="mandatory providers")

        with self.changed("caller.bx", "delay(op, x)", "delay(op, x + u2:1)"):
            self.build("rtl", "second_rtl")
            self.assertFalse(self.ran("BxVerifyIr"))
            link, = self.ran("BxVerifiedLink")
            self.assertIn(contract, link["inputs"])
            self.assertNotEqual((self.outputs / "checked.block.ir").read_bytes(), checked)
        self.build("rtl")

        for name, before, after in [
            ("spec/Delay/Expected.lean", ":= 0", ":= 1"),
            ("proof/Delay/Correct.lean", "· rfl", "· exact False.elim"),
            ("delay.ir", "reset_value=0", "reset_value=1"),
            ("delay.ir", "identity(a,", "identity(b,"),
        ]:
            with self.subTest(change=before), self.changed(name, before, after):
                failure = self.build("rtl", error="Correct.lean:")
                self.assertRegex(failure, r"Correct\.lean:\d+:\d+: error")
                self.assertFalse(certificate.exists())
                self.assertFalse(self.ran("BxVerifiedLink"))
                self.assertFalse(self.ran("BlockIrToSv"))
            self.build("rtl")

        # The specification delays the encoded bits for any encoding. Changing
        # the owner's import must still regenerate the verified interface.
        with self.changed("protocol.x", "FREE = 2, DEQUEUE = 3", "FREE = 3, DEQUEUE = 2"):
            self.build("verified_delay")
            changed, = self.ran("BxVerifyIr")
            self.assertFalse(changed["cacheHit"])
            self.assertNotEqual(certificate.read_bytes(), contents)
        self.build("rtl")

        self.check_swapped_import()
        for root in ["/tmp", "../../outside"]:
            self.build("rtl", imports=root, error="BX contract imports must stay inside the declared source tree")

    def check_swapped_import(self):
        # Give just one caller a private copy at the same logical import path.
        relative = "shadow/testdata/bx_contract/protocol.x"
        shadow = self.package / relative
        shadow.parent.mkdir(parents=True)
        shutil.copyfile(self.package / "protocol.x", shadow)
        build = self.package / "BUILD.bazel"
        with build.open("a") as f:
            f.write(f'\ndslx_library(name = "private_protocol", srcs = ["{relative}"])\n')
        caller = 'srcs = ["caller.bx"],\n    dslx_deps = [":protocol"]'
        with self.changed("BUILD.bazel", caller, caller.replace(":protocol", ":private_protocol")):
            self.build("rtl")
            with self.changed(relative, "FREE = 2, DEQUEUE = 3", "FREE = 3, DEQUEUE = 2"):
                self.build("ordinary", "second_rtl")
                self.assertTrue(self.ran("BX2IR"))
                self.assertFalse(self.ran("BxVerifyIr"))
                self.build("rtl", error="does not match the verified contract")
                self.assertFalse(self.ran("BxVerifyIr"))
                self.assertFalse(self.ran("BlockIrToSv"))


if __name__ == "__main__":
    unittest.main()
