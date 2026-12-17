# SPDX-License-Identifier: Apache-2.0
#
# This smoke suite exercises the registered-toolchain behavior that ChiliRT
# depends on. Each test creates a temporary Bazel workspace that registers
# @lazy_xls_toolchain, then checks the contract from a consumer's point of view:
# runtime-only targets and package loading may inspect toolchain metadata, but
# they must not install, compile, stage, or otherwise require xlsynth-driver.
# Tests that build @lazy_xls_toolchain//:xlsynth-driver are the explicit
# driver-user side of the same contract; they verify that driver materialization
# happens only for driver-backed targets and that local or installed driver
# files are declared Bazel action inputs.

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True

import materialize_xls_bundle


BAZEL_COMMAND_TIMEOUT_SECONDS = int(os.environ.get("REGISTERED_TOOLCHAIN_SMOKE_BAZEL_TIMEOUT", "240"))
RULES_XLSYNTH_REPO_ROOT = Path(
    os.environ.get("RULES_XLSYNTH_REPO_ROOT", Path(__file__).resolve().parent)
).resolve()


def rules_xlsynth_source_file(name):
    path = RULES_XLSYNTH_REPO_ROOT / name
    if not path.exists():
        raise RuntimeError("{} is missing from {}".format(name, RULES_XLSYNTH_REPO_ROOT))
    return path


def minimal_tool_path_env(bazel_path):
    path_dirs = [str(Path(bazel_path).parent), "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    return os.pathsep.join(path_dirs)


def write_text_file(path, content, mode = None):
    path.write_text(content, encoding = "utf-8")
    if mode != None:
        path.chmod(mode)


def copy_runfile(source_name, dest):
    shutil.copy2(rules_xlsynth_source_file(source_name), dest)


def create_minimal_rules_xlsynth_repo(repo_root, include_dslx = False):
    repo_root.mkdir()
    write_text_file(
        repo_root / "MODULE.bazel",
        """
module(name = "rules_xlsynth")

bazel_dep(name = "bazel_skylib", version = "1.6.1")
bazel_dep(name = "rules_cc", version = "0.2.11")
""".lstrip(),
    )
    write_text_file(
        repo_root / "BUILD.bazel",
        """
exports_files(["materialize_xls_bundle.py"])

toolchain_type(
    name = "toolchain_type",
    visibility = ["//visibility:public"],
)
""".lstrip(),
    )
    copy_runfile("extensions.bzl", repo_root / "extensions.bzl")
    copy_runfile("xls_toolchain.bzl", repo_root / "xls_toolchain.bzl")
    copy_runfile("materialize_xls_bundle.py", repo_root / "materialize_xls_bundle.py")
    if include_dslx:
        copy_runfile("dslx_provider.bzl", repo_root / "dslx_provider.bzl")
        copy_runfile("env_helpers.bzl", repo_root / "env_helpers.bzl")
        config_root = repo_root / "config"
        config_root.mkdir()
        copy_runfile("config/BUILD.bazel", config_root / "BUILD.bazel")


def build_minimal_shared_library(output_path):
    source_path = output_path.with_suffix(".c")
    write_text_file(source_path, "int rules_xlsynth_runtime_probe(void) { return 0; }\n")

    if sys.platform == "darwin":
        command = [
            "cc",
            "-dynamiclib",
            "-install_name",
            "@rpath/{}".format(output_path.name),
            "-o",
            str(output_path),
            str(source_path),
        ]
    else:
        command = [
            "cc",
            "-shared",
            "-fPIC",
            "-Wl,-soname,{}".format(output_path.name),
            "-o",
            str(output_path),
            str(source_path),
        ]
    subprocess.run(command, check = True)


def create_local_runtime_bundle(root):
    tools_root = root / "tools"
    stdlib_root = root / "stdlib"
    tools_root.mkdir(parents = True)
    stdlib_root.mkdir(parents = True)
    write_text_file(stdlib_root / "std.x", "pub fn id(x: u1) -> u1 { x }\n")
    for tool_name in materialize_xls_bundle.TOOL_BINARIES:
        write_text_file(tools_root / tool_name, "#!/bin/sh\nexit 127\n", 0o755)

    libxls_name = "libxls.dylib" if sys.platform == "darwin" else "libxls.so"
    libxls_path = root / libxls_name
    build_minimal_shared_library(libxls_path)
    return {
        "tools_root": tools_root,
        "stdlib_root": stdlib_root,
        "libxls_path": libxls_path,
    }


def create_installed_runtime_bundle(installed_tools_root_prefix, xls_version):
    installed_version_root = installed_tools_root_prefix / "v{}".format(xls_version)
    stdlib_root = installed_version_root / "xls" / "dslx" / "stdlib"
    installed_version_root.mkdir(parents = True)
    stdlib_root.mkdir(parents = True)
    write_text_file(stdlib_root / "std.x", "pub fn id(x: u1) -> u1 { x }\n")
    for tool_name in materialize_xls_bundle.TOOL_BINARIES:
        write_text_file(installed_version_root / tool_name, "#!/bin/sh\nexit 127\n", 0o755)

    libxls_name = "libxls.dylib" if sys.platform == "darwin" else "libxls.so"
    libxls_path = installed_version_root / libxls_name
    build_minimal_shared_library(libxls_path)
    return {
        "installed_tools_root_prefix": installed_tools_root_prefix,
        "tools_root": installed_version_root,
        "stdlib_root": stdlib_root,
        "libxls_path": libxls_path,
    }


def installed_driver_path(installed_driver_root_prefix, driver_version):
    return installed_driver_root_prefix / driver_version / "bin" / "xlsynth-driver"


def write_versioned_driver(path, marker, driver_version = "0.33.0"):
    write_text_file(
        path,
        """#!/bin/sh
if [ "${{1:-}}" = "--version" ]; then
  printf 'xlsynth-driver {driver_version} {marker}\\n'
  exit 0
fi
printf 'unexpected fake driver execution {marker}\\n' >&2
exit 1
""".format(driver_version = driver_version, marker = marker),
        0o755,
    )


def create_runtime_only_workspace(workspace_root, rules_xlsynth_root, local_bundle, local_driver_path = None):
    workspace_root.mkdir()
    local_driver_attr = "" if local_driver_path == None else """
    local_driver_path = "{local_driver_path}",
""".format(local_driver_path = local_driver_path)
    write_text_file(
        workspace_root / "MODULE.bazel",
        """
module(name = "registered_runtime_only")

bazel_dep(name = "rules_xlsynth", version = "0.0.0")
local_path_override(
    module_name = "rules_xlsynth",
    path = "{rules_xlsynth_root}",
)

xls = use_extension("@rules_xlsynth//:extensions.bzl", "xls")
xls.toolchain(
    name = "lazy_xls",
    artifact_source = "local_paths",
    local_tools_path = "{tools_root}",
    local_dslx_stdlib_path = "{stdlib_root}",
    local_libxls_path = "{libxls_path}",
{local_driver_attr}
)
use_repo(
    xls,
    "lazy_xls_runtime",
    "lazy_xls_toolchain",
)
register_toolchains("@lazy_xls_toolchain//:all")
""".format(
            rules_xlsynth_root = rules_xlsynth_root,
            tools_root = local_bundle["tools_root"],
            stdlib_root = local_bundle["stdlib_root"],
            libxls_path = local_bundle["libxls_path"],
            local_driver_attr = local_driver_attr,
        ).lstrip(),
    )
    write_text_file(
        workspace_root / "BUILD.bazel",
        """
filegroup(
    name = "runtime_inputs",
    srcs = ["@lazy_xls_runtime//:xlsynth_sys_runtime_files"],
)
""".lstrip(),
    )


def create_auto_installed_workspace(
        workspace_root,
        rules_xlsynth_root,
        local_bundle,
        installed_driver_root_prefix,
        xls_version = "0.38.0",
        driver_version = "0.33.0",
        include_dslx = False):
    workspace_root.mkdir()
    write_text_file(
        workspace_root / "MODULE.bazel",
        """
module(name = "auto_installed_toolchain")

bazel_dep(name = "rules_xlsynth", version = "0.0.0")
local_path_override(
    module_name = "rules_xlsynth",
    path = "{rules_xlsynth_root}",
)

xls = use_extension("@rules_xlsynth//:extensions.bzl", "xls")
xls.toolchain(
    name = "lazy_xls",
    artifact_source = "auto",
    xls_version = "{xls_version}",
    xlsynth_driver_version = "{driver_version}",
    installed_tools_root_prefix = "{installed_tools_root_prefix}",
    installed_driver_root_prefix = "{installed_driver_root_prefix}",
)
use_repo(
    xls,
    "lazy_xls_runtime",
    "lazy_xls_toolchain",
)
register_toolchains("@lazy_xls_toolchain//:all")
""".format(
            driver_version = driver_version,
            installed_driver_root_prefix = installed_driver_root_prefix,
            installed_tools_root_prefix = local_bundle["installed_tools_root_prefix"],
            rules_xlsynth_root = rules_xlsynth_root,
            xls_version = xls_version,
        ).lstrip(),
    )
    if include_dslx:
        build_content = """
load("@rules_xlsynth//:dslx_provider.bzl", "dslx_library")

dslx_library(
    name = "installed_auto_library",
    srcs = ["installed_auto.x"],
)
""".lstrip()
        write_text_file(workspace_root / "installed_auto.x", "pub fn id(x: u1) -> u1 { x }\n")
    else:
        build_content = ""
    write_text_file(workspace_root / "BUILD.bazel", build_content)


def run_nested_bazel(bazel_path, output_user_root, workspace_root, env, args):
    cmdline = [
        bazel_path,
        "--bazelrc=/dev/null",
        "--max_idle_secs=5",
        "--output_user_root={}".format(output_user_root),
    ] + args
    print("Running nested workspace command: " + subprocess.list2cmdline(cmdline), flush = True)
    return subprocess.run(
        cmdline,
        cwd = workspace_root,
        env = env,
        stdout = subprocess.PIPE,
        stderr = subprocess.PIPE,
        universal_newlines = True,
        check = False,
        timeout = BAZEL_COMMAND_TIMEOUT_SECONDS,
    )


def query_single_output_file(bazel_path, output_user_root, workspace_root, env, label):
    result = run_nested_bazel(
        bazel_path,
        output_user_root,
        workspace_root,
        env,
        ["cquery", label, "--output=files"],
    )
    combined_output = "{}\n{}".format(result.stdout, result.stderr)
    if result.returncode != 0:
        raise RuntimeError(combined_output)
    outputs = [
        line.strip()
        for line in result.stdout.splitlines()
        if line.strip()
    ]
    if len(outputs) != 1:
        raise RuntimeError("Expected one output for {}, got {}\n{}".format(label, outputs, combined_output))
    output_path = Path(outputs[0])
    if output_path.is_absolute():
        return output_path
    return workspace_root / output_path


def paths_with_basename(root, basename):
    return sorted(path for path in root.rglob(basename))


class RegisteredRuntimeOnlyTest(unittest.TestCase):
    def create_nested_workspace(self, root, local_driver_path = None):
        rules_xlsynth_root = root / "rules_xlsynth"
        create_minimal_rules_xlsynth_repo(rules_xlsynth_root)
        local_bundle = create_local_runtime_bundle(root / "local_xls")
        workspace_root = root / "workspace"
        create_runtime_only_workspace(workspace_root, rules_xlsynth_root, local_bundle, local_driver_path)
        return workspace_root

    def test_00_registered_toolchain_does_not_require_driver_for_runtime_files(self):
        bazel_path = shutil.which("bazel")
        if bazel_path == None:
            self.skipTest("bazel is not on PATH")

        with tempfile.TemporaryDirectory() as tempdir:
            root = Path(tempdir)
            workspace_root = self.create_nested_workspace(root)
            env = dict(os.environ)
            env["PATH"] = minimal_tool_path_env(bazel_path)
            output_user_root = root / "bazel_output_user_root"
            result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                ["build", "//:runtime_inputs"],
            )

        combined_output = "{}\n{}".format(result.stdout, result.stderr)
        self.assertEqual(result.returncode, 0, combined_output)
        self.assertNotIn("xlsynth-driver", combined_output)
        self.assertNotIn("rustup", combined_output)
        self.assertNotIn("cargo", combined_output.lower())

    def test_03_local_paths_without_driver_path_fails_when_driver_is_built(self):
        bazel_path = shutil.which("bazel")
        if bazel_path == None:
            self.skipTest("bazel is not on PATH")

        with tempfile.TemporaryDirectory() as tempdir:
            root = Path(tempdir)
            workspace_root = self.create_nested_workspace(root)
            env = dict(os.environ)
            env["PATH"] = minimal_tool_path_env(bazel_path)
            output_user_root = root / "bazel_output_user_root"
            result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                ["build", "@lazy_xls_toolchain//:xlsynth-driver"],
            )

        combined_output = "{}\n{}".format(result.stdout, result.stderr)
        self.assertNotEqual(result.returncode, 0, combined_output)
        self.assertIn("local_paths driver materialization requires local_driver_path", combined_output)

    def test_03_local_driver_file_is_declared_action_input(self):
        bazel_path = shutil.which("bazel")
        if bazel_path == None:
            self.skipTest("bazel is not on PATH")

        with tempfile.TemporaryDirectory() as tempdir:
            root = Path(tempdir)
            local_driver = root / "local_driver" / "xlsynth-driver"
            local_driver.parent.mkdir()
            write_text_file(local_driver, "#!/bin/sh\n# version-one\n", 0o755)
            workspace_root = self.create_nested_workspace(root, local_driver)
            env = dict(os.environ)
            env["PATH"] = minimal_tool_path_env(bazel_path)
            output_user_root = root / "bazel_output_user_root"

            first_result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                ["build", "@lazy_xls_toolchain//:xlsynth-driver"],
            )
            self.assertEqual(first_result.returncode, 0, "{}\n{}".format(first_result.stdout, first_result.stderr))
            driver_output = query_single_output_file(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                "@lazy_xls_toolchain//:xlsynth-driver",
            )
            self.assertEqual(driver_output.read_text(encoding = "utf-8"), "#!/bin/sh\n# version-one\n")

            write_text_file(local_driver, "#!/bin/sh\n# version-two\n", 0o755)
            second_result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                ["build", "@lazy_xls_toolchain//:xlsynth-driver"],
            )
            self.assertEqual(second_result.returncode, 0, "{}\n{}".format(second_result.stdout, second_result.stderr))
            self.assertEqual(driver_output.read_text(encoding = "utf-8"), "#!/bin/sh\n# version-two\n")

    def test_04_auto_installed_driver_file_is_declared_action_input(self):
        bazel_path = shutil.which("bazel")
        if bazel_path == None:
            self.skipTest("bazel is not on PATH")

        with tempfile.TemporaryDirectory() as tempdir:
            root = Path(tempdir)
            driver_version = "0.33.0"
            installed_driver_root_prefix = root / "installed_driver"
            installed_driver = installed_driver_path(installed_driver_root_prefix, driver_version)
            installed_driver.parent.mkdir(parents = True)
            write_versioned_driver(installed_driver, "version-one", driver_version)

            rules_xlsynth_root = root / "rules_xlsynth"
            create_minimal_rules_xlsynth_repo(rules_xlsynth_root)
            local_bundle = create_installed_runtime_bundle(root / "installed_tools", "0.38.0")
            workspace_root = root / "workspace"
            create_auto_installed_workspace(
                workspace_root,
                rules_xlsynth_root,
                local_bundle,
                installed_driver_root_prefix,
                driver_version = driver_version,
            )
            env = dict(os.environ)
            env["PATH"] = minimal_tool_path_env(bazel_path)
            output_user_root = root / "bazel_output_user_root"

            first_result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                ["build", "//:all", "@lazy_xls_toolchain//:xlsynth-driver"],
            )
            self.assertEqual(first_result.returncode, 0, "{}\n{}".format(first_result.stdout, first_result.stderr))
            driver_output = query_single_output_file(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                "@lazy_xls_toolchain//:xlsynth-driver",
            )
            self.assertIn("version-one", driver_output.read_text(encoding = "utf-8"))

            write_versioned_driver(installed_driver, "version-two", driver_version)
            second_result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                ["build", "@lazy_xls_toolchain//:xlsynth-driver"],
            )
            self.assertEqual(second_result.returncode, 0, "{}\n{}".format(second_result.stdout, second_result.stderr))
            driver_text = driver_output.read_text(encoding = "utf-8")
            self.assertIn("version-two", driver_text)
            self.assertNotIn("version-one", driver_text)

    def test_external_bx_stdlib_in_compile_and_test_runfiles(self):
        bazel_path = shutil.which("bazel")
        if bazel_path == None:
            self.skipTest("bazel is not on PATH")

        with tempfile.TemporaryDirectory() as tempdir:
            root = Path(tempdir)
            driver_prefix = root / "installed_driver"
            driver = installed_driver_path(driver_prefix, "0.92.0")
            driver.parent.mkdir(parents = True)
            # Resolve imports from the driver's actual working directory, not
            # from the execroot or the location of the generated TOML file.
            write_text_file(driver, """#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

if sys.argv[1] == "--version":
    print("xlsynth-driver 0.92.0")
    sys.exit(0)

selected, extra = os.environ["LD_LIBRARY_PATH"].split(":", 1)
assert (Path(selected) / ("libxls.dylib" if sys.platform == "darwin" else "libxls.so")).is_file()
assert extra == "/extra/driver-libs", extra
if sys.argv[1] == "export-bx-stdlib":
    dest = Path(sys.argv[sys.argv.index("--output-dir") + 1])
    dest.mkdir(exist_ok=True)
    (dest / "delay_block.bx").write_text("exported")
    (dest / "counter.x").write_text("bundled")
    (dest / "bit_scans.x").write_text("bundled")
    (dest / "nested").mkdir()
    (dest / "nested" / "counter.x").write_text("nested")
    (dest / "nested" / "other.x").write_text("other")
elif sys.argv[2] == "block2sv":
    assert Path(sys.argv[3]).read_text() == "lowered"
    print("module example; endmodule")
else:
    assert sys.argv[2] in ("bx2ir", "bx-test", "bx-prove-quickcheck", "bx-prove-invariant"), sys.argv
    source = Path(sys.argv[3])
    assert "use delay_block;" in source.read_text()
    config = Path(sys.argv[1].split("=", 1)[1]).read_text()
    roots = json.loads(config.split("dslx_path = ", 1)[1].splitlines()[0])
    assert Path(roots[-2]) == source.parent, roots
    fallback = Path(roots[-1])
    assert (fallback / "delay_block.bx").read_text() == "exported", (Path.cwd(), roots)
    assert (fallback / "nested" / "counter.x").read_text() == "nested"
    assert (fallback / "nested" / "other.x").read_text() == "other"
    for name in ("counter", "bit_scans"):
        local = (source.parent / (name + ".bx")).is_file()
        assert local == (source.name == "stdlib_shadow.bx")
        assert (fallback / (name + ".x")).is_file() != local
    print("package example")
""", 0o755)

            # Keep every BX source and target outside the main workspace.
            workspace = root / "workspace"
            runtime = create_installed_runtime_bundle(root / "installed_tools", "0.65.2")
            # Unlike the shell-wrapped driver, opt_main receives a literal env.
            write_text_file(runtime["tools_root"] / "opt_main", """#!/bin/sh
set -eu
test -f "$LD_LIBRARY_PATH/libxls.so" || test -f "$LD_LIBRARY_PATH/libxls.dylib"
printf lowered > "${3#--output_path=}"
""", 0o755)
            create_auto_installed_workspace(
                workspace,
                RULES_XLSYNTH_REPO_ROOT,
                runtime,
                driver_prefix,
                xls_version = "0.65.2",
                driver_version = "0.92.0",
            )
            output_user_root = root / "bazel_output_user_root"
            env = dict(os.environ, PATH = minimal_tool_path_env(bazel_path))
            # Inspect the copy action before Bazel has expanded the stdlib tree.
            result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace,
                env,
                ["aquery", 'mnemonic("BxStdlibFallback", @rules_xlsynth//sample_bx:stdlib_shadow_ir)'],
            )
            self.assertEqual(result.returncode, 0, "{}\n{}".format(result.stdout, result.stderr))
            self.assertIn("BxStdlibFallback", result.stdout)
            result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace,
                env,
                [
                    "test", "--test_output=errors",
                    "--action_env=LD_LIBRARY_PATH=/extra/driver-libs",
                    "--test_env=LD_LIBRARY_PATH=/extra/driver-libs",
                    "@rules_xlsynth//sample_bx:stdlib_ir",
                    "@rules_xlsynth//sample_bx:stdlib_sv",
                    "@rules_xlsynth//sample_bx:stdlib_test",
                    "@rules_xlsynth//sample_bx:stdlib_quickcheck_proof_test",
                    "@rules_xlsynth//sample_bx:stdlib_invariant_proof_test",
                    "@rules_xlsynth//sample_bx:stdlib_shadow_ir",
                    "@rules_xlsynth//sample_bx:stdlib_shadow_test",
                ],
            )
            self.assertEqual(result.returncode, 0, "{}\n{}".format(result.stdout, result.stderr))

    def test_02_auto_installed_toolchain_load_does_not_stage_host_driver(self):
        bazel_path = shutil.which("bazel")
        if bazel_path == None:
            self.skipTest("bazel is not on PATH")

        with tempfile.TemporaryDirectory() as tempdir:
            root = Path(tempdir)
            driver_version = "0.33.0"
            installed_driver_root_prefix = root / "installed_driver"
            installed_driver = installed_driver_path(installed_driver_root_prefix, driver_version)
            installed_driver.parent.mkdir(parents = True)
            write_versioned_driver(installed_driver, "version-one", driver_version)

            rules_xlsynth_root = root / "rules_xlsynth"
            create_minimal_rules_xlsynth_repo(rules_xlsynth_root, include_dslx = True)
            local_bundle = create_installed_runtime_bundle(root / "installed_tools", "0.38.0")
            workspace_root = root / "workspace"
            create_auto_installed_workspace(
                workspace_root,
                rules_xlsynth_root,
                local_bundle,
                installed_driver_root_prefix,
                driver_version = driver_version,
                include_dslx = True,
            )
            git_producer_revisions = {
                "xls_git_revision": "4089AC95A5119C290C4C1798313BE6B4FEC28B63",
                "xlsynth_driver_git_revision": "ABF357906F1B0B9877EEC6097B0F9C458F8D09A8",
            }
            with (workspace_root / "MODULE.bazel").open("a", encoding = "utf-8") as module_file:
                module_file.write(
                    """
xls.toolchain(
    name = "git_probe_xls",
    artifact_source = "download_only",
    xls_git_revision = "{xls_git_revision}",
    xlsynth_driver_git_revision = "{xlsynth_driver_git_revision}",
)
use_repo(xls, "git_probe_xls_toolchain")
""".format(**git_producer_revisions)
                )
            env = dict(os.environ)
            env["PATH"] = minimal_tool_path_env(bazel_path)
            output_user_root = root / "bazel_output_user_root"
            result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                ["query", "@lazy_xls_toolchain//:all"],
            )
            combined_output = "{}\n{}".format(result.stdout, result.stderr)
            self.assertEqual(result.returncode, 0, combined_output)
            self.assertIn("@lazy_xls_toolchain//:xlsynth-driver", combined_output)
            staged_host_drivers = paths_with_basename(output_user_root, "host_xlsynth-driver")
            git_result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                ["query", "--output=build", "@git_probe_xls_toolchain//:bundle"],
            )
            self.assertEqual(git_result.returncode, 0, "{}\n{}".format(git_result.stdout, git_result.stderr))
            for attribute, revision in git_producer_revisions.items():
                self.assertIn('{} = "{}"'.format(attribute, revision), git_result.stdout)
            metadata_result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                ["build", "--output_groups=selected_toolchain", "//:installed_auto_library"],
            )
            self.assertEqual(
                metadata_result.returncode,
                0,
                "{}\n{}".format(metadata_result.stdout, metadata_result.stderr),
            )
            metadata_path = workspace_root / "bazel-bin" / "installed_auto_library.selected_toolchain.json"
            metadata = json.loads(metadata_path.read_text(encoding = "utf-8"))
            typecheck_path = workspace_root / "bazel-bin" / "installed_auto_library.typecheck"
            typecheck_was_executed = typecheck_path.exists()

        self.assertEqual(
            metadata,
            {
                "schema_version": 1,
                "xls_pin": {"kind": "release_tag", "value": "v0.38.0"},
                "xlsynth_crate_pin": {"kind": "release_tag", "value": "v0.33.0"},
            },
        )
        self.assertFalse(typecheck_was_executed)
        self.assertEqual(staged_host_drivers, [])

    def test_01_toolchain_package_load_does_not_materialize_driver(self):
        bazel_path = shutil.which("bazel")
        if bazel_path == None:
            self.skipTest("bazel is not on PATH")

        with tempfile.TemporaryDirectory() as tempdir:
            root = Path(tempdir)
            workspace_root = self.create_nested_workspace(root)
            env = dict(os.environ)
            env["PATH"] = minimal_tool_path_env(bazel_path)
            output_user_root = root / "bazel_output_user_root"
            result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                ["query", "--output=build", "@lazy_xls_toolchain//:bundle"],
            )

        combined_output = "{}\n{}".format(result.stdout, result.stderr)
        self.assertEqual(result.returncode, 0, combined_output)
        self.assertIn("@lazy_xls_toolchain//:xlsynth-driver", combined_output)
        self.assertIn("driver_supports_sv_enum_case_naming_policy = False", result.stdout)
        self.assertIn("driver_supports_sv_struct_field_ordering = False", result.stdout)
        self.assertNotIn("Installing xlsynth-driver", combined_output)
        self.assertNotIn("Compiling xlsynth-driver", combined_output)
        self.assertNotIn("rustup", combined_output)
        self.assertNotIn("cargo", combined_output.lower())

    def test_01_local_driver_package_load_advertises_current_flags(self):
        bazel_path = shutil.which("bazel")
        if bazel_path == None:
            self.skipTest("bazel is not on PATH")

        with tempfile.TemporaryDirectory() as tempdir:
            root = Path(tempdir)
            local_driver = root / "local_driver" / "xlsynth-driver"
            local_driver.parent.mkdir()
            write_text_file(
                local_driver,
                "#!/bin/sh\nprintf 'local driver should not run during query\\n' >&2\nexit 42\n",
                0o755,
            )
            workspace_root = self.create_nested_workspace(root, local_driver)
            env = dict(os.environ)
            env["PATH"] = minimal_tool_path_env(bazel_path)
            output_user_root = root / "bazel_output_user_root"
            result = run_nested_bazel(
                bazel_path,
                output_user_root,
                workspace_root,
                env,
                ["query", "--output=build", "@lazy_xls_toolchain//:bundle"],
            )

        combined_output = "{}\n{}".format(result.stdout, result.stderr)
        self.assertEqual(result.returncode, 0, combined_output)
        self.assertIn("driver_supports_sv_enum_case_naming_policy = True", result.stdout)
        self.assertIn("driver_supports_sv_struct_field_ordering = True", result.stdout)
        self.assertNotIn("local driver should not run during query", combined_output)


if __name__ == "__main__":
    unittest.main()
