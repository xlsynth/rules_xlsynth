def python_runner_source():
    """Returns the embedded xlsynth_runner.py source.

    The returned program reads a declared toolchain TOML input and invokes the
    driver ('driver'), a native tool ('tool'), or Bitwuzla QuickCheck proofs
    ('quickcheck').

    """
    return """#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0

import argparse
import ast
import os
import shutil
import subprocess
import sys
from enum import Enum
from typing import Any, Dict, List, NamedTuple, Optional


_TOOL_CONFIG = {
    "ir_converter_main": {
        "base_flags": [],
        "dslx_config": True,
        "dslx_scalar_settings": [],
        "needs_dslx_stdlib_flag": True,
    },
    "dslx_interpreter_main": {
        "base_flags": ["--compare=jit", "--alsologtostderr"],
        "dslx_config": True,
        "dslx_scalar_settings": [],
        "needs_dslx_stdlib_flag": True,
    },
    "prove_quickcheck_main": {
        "base_flags": ["--alsologtostderr"],
        "dslx_config": True,
        "dslx_scalar_settings": [],
        "needs_dslx_stdlib_flag": True,
    },
    "typecheck_main": {
        "base_flags": [],
        "dslx_config": True,
        "dslx_scalar_settings": [],
        "needs_dslx_stdlib_flag": True,
    },
    "dslx_fmt": {
        "base_flags": [],
        "dslx_config": False,
        "dslx_scalar_settings": [],
        "needs_dslx_stdlib_flag": False,
    },
}


class EnvFlagMode(Enum):
    PASSTHROUGH_IF_NONEMPTY = "passthrough_if_nonempty"


class EnvFlagSpec(NamedTuple):
    flag_name: str
    mode: EnvFlagMode


_DSLX_FLAG_SPECS: Dict[str, EnvFlagSpec] = {
    "dslx_path":
    EnvFlagSpec("dslx_path", EnvFlagMode.PASSTHROUGH_IF_NONEMPTY),
    "enable_warnings":
    EnvFlagSpec("enable_warnings", EnvFlagMode.PASSTHROUGH_IF_NONEMPTY),
    "disable_warnings":
    EnvFlagSpec("disable_warnings", EnvFlagMode.PASSTHROUGH_IF_NONEMPTY),
}


def _setting_flag_builder(setting_name: str, value: str) -> List[str]:
    spec = _DSLX_FLAG_SPECS.get(setting_name)
    if not spec:
        return []

    if spec.mode == EnvFlagMode.PASSTHROUGH_IF_NONEMPTY:
        return [f"--{spec.flag_name}={value}"] if value else []

    return []


def _parse_scalar(value_text: str) -> Any:
    if value_text == "true":
        return True
    if value_text == "false":
        return False
    return ast.literal_eval(value_text)


def _parse_toolchain_toml(path: str) -> Dict[str, Any]:
    parsed: Dict[str, Any] = {}
    section_stack: List[str] = []
    with open(path, "r", encoding = "utf-8") as f:
        for raw_line in f:
            line = raw_line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("[") and line.endswith("]"):
                section_stack = line[1:-1].split(".")
                continue
            key, value_text = line.split("=", 1)
            key = key.strip()
            value_text = value_text.strip()
            target = parsed
            for section_name in section_stack:
                target = target.setdefault(section_name, {})
            target[key] = _parse_scalar(value_text)
    return parsed


def _toolchain_dslx_config(toolchain_data: Dict[str, Any]) -> Dict[str, Any]:
    toolchain_section = toolchain_data.get("toolchain", {})
    return toolchain_section.get("dslx", {})


def _toolchain_tool_path(toolchain_data: Dict[str, Any]) -> str:
    toolchain_section = toolchain_data.get("toolchain", {})
    tool_path = toolchain_section.get("tool_path", "")
    return _resolve_runtime_path(tool_path)


def _runfiles_roots() -> List[str]:
    roots: List[str] = []
    for env_var in ["RUNFILES_DIR", "TEST_SRCDIR"]:
        value = os.environ.get(env_var)
        if value and value not in roots:
            roots.append(value)
    return roots


def _runfiles_candidates(path: str) -> List[str]:
    candidates = [path]
    for marker in ["external/", "_main/"]:
        marker_index = path.find(marker)
        if marker_index != -1:
            candidate = path[marker_index + len(marker):]
            if candidate not in candidates:
                candidates.append(candidate)
            prefixed = "_main/" + candidate
            if prefixed not in candidates:
                candidates.append(prefixed)
    return candidates


def _resolve_runtime_path(path: str) -> str:
    if not path or os.path.isabs(path):
        return path

    for root in _runfiles_roots():
        for candidate in _runfiles_candidates(path):
            resolved = os.path.join(root, candidate)
            if os.path.exists(resolved):
                return resolved
    return path


def _resolve_executable_path(path: str) -> str:
    return _resolve_runtime_path(path)


def _runtime_library_env_var(sys_platform: str) -> str:
    if sys_platform == "darwin":
        return "DYLD_LIBRARY_PATH"
    return "LD_LIBRARY_PATH"


def _build_extra_args_for_tool(tool: str, toolchain_data: Dict[str, Any]) -> List[str]:
    cfg = _TOOL_CONFIG.get(tool)
    if not cfg:
        return []
    dslx_cfg = _toolchain_dslx_config(toolchain_data)
    extra: List[str] = []
    if cfg.get("needs_dslx_stdlib_flag", True):
        stdlib = _resolve_runtime_path(dslx_cfg.get("dslx_stdlib_path", ""))
        if not stdlib:
            raise RuntimeError("Toolchain TOML is missing toolchain.dslx.dslx_stdlib_path")
        extra.append(f"--dslx_stdlib_path={stdlib}")
    extra.extend(cfg.get("base_flags", []))
    if cfg.get("dslx_config"):
        list_settings = [
            ("dslx_path", ":"),
            ("enable_warnings", ","),
            ("disable_warnings", ","),
        ]
        for setting_name, separator in list_settings:
            values = dslx_cfg.get(setting_name, [])
            joined = separator.join(values)
            extra.extend(_setting_flag_builder(setting_name, joined))
        for setting_name in cfg.get("dslx_scalar_settings", []):
            setting_value = dslx_cfg.get(setting_name)
            if setting_value is not None:
                extra.extend(_setting_flag_builder(
                    setting_name,
                    "true" if setting_value else "false",
                ))
    return extra


def _runtime_env(
        runtime_library_path: str,
        extra_env: Optional[Dict[str, str]],
        sys_platform: str = sys.platform) -> Dict[str, str]:
    env = os.environ.copy()
    resolved_runtime_library_path = _resolve_runtime_path(runtime_library_path)
    if resolved_runtime_library_path:
        runtime_env_var = _runtime_library_env_var(sys_platform)
        existing = env.get(runtime_env_var, "")
        env[runtime_env_var] = (
            resolved_runtime_library_path
            if not existing
            else resolved_runtime_library_path + os.pathsep + existing
        )
    if extra_env is not None:
        for key, value in extra_env.items():
            if value:
                env[key] = value
    return env


def _run_subprocess(
        cmd: List[str],
        *,
        extra_env: Optional[Dict[str, str]] = None,
        runtime_library_path: str,
        stdout_path: str,
        sys_platform: str = sys.platform) -> int:
    env = _runtime_env(runtime_library_path, extra_env, sys_platform)
    stdout_handle = None
    stdout_stream = None
    if stdout_path:
        stdout_handle = open(stdout_path, "wb")
        stdout_stream = stdout_handle
    try:
        proc = subprocess.run(cmd, check = False, env = env, stdout = stdout_stream)
        return proc.returncode
    finally:
        if stdout_handle is not None:
            stdout_handle.close()


def _driver(args: argparse.Namespace) -> int:
    toolchain_data = _parse_toolchain_toml(args.toolchain)
    extra_env = {}
    tool_path = _toolchain_tool_path(toolchain_data)
    if tool_path:
        # Older driver releases still discover external prover tools through
        # XLSYNTH_TOOLS even when --toolchain is provided.
        extra_env["XLSYNTH_TOOLS"] = tool_path
    cmd = [
        _resolve_executable_path(args.driver_path),
        f"--toolchain={args.toolchain}",
        args.subcommand,
    ]
    passthrough = list(args.passthrough)
    # Release, Git and local builds can have the same version string but
    # different flags. Check the selected command before requesting XLS IR.
    if "--ir-format=xls-compatible" in passthrough:
        help_text = subprocess.check_output(
            cmd + ["--help"],
            env = _runtime_env(args.runtime_library_path, extra_env),
        )
        if b"--ir-format" not in help_text:
            passthrough.remove("--ir-format=xls-compatible")
            if args.subcommand == "ir-round-trip":
                # Older BX drivers already emit XLS IR for opt_main.
                source, = passthrough
                shutil.copyfile(source, args.stdout_path)
                return 0
    return _run_subprocess(
        cmd + passthrough,
        extra_env = extra_env,
        runtime_library_path = args.runtime_library_path,
        stdout_path = args.stdout_path,
    )


def _quickcheck(args: argparse.Namespace) -> int:
    \"""Run Bitwuzla QuickCheck proofs with the configured DSLX warning policy.\"""
    dslx_config = _toolchain_dslx_config(_parse_toolchain_toml(args.toolchain))
    passthrough = [
        "--dslx_input_file", args.dslx_input_file,
        "--solver", "bitwuzla",
        "--assertion-semantics", "never",
    ]
    stdlib = _resolve_runtime_path(dslx_config.get("dslx_stdlib_path", ""))
    if stdlib:
        passthrough.extend(["--dslx_stdlib_path", stdlib])
    import_paths = dslx_config.get("dslx_path", [])
    if import_paths:
        passthrough.extend(["--dslx_path", ";".join(import_paths)])
    if args.top:
        # The driver uses substring matching; the Bazel rule promises a full match.
        passthrough.extend(["--test_filter", "^(?:" + args.top + ")$"])

    # Keep the driver's JSON as a Bazel test artifact; Bazel supplies its own
    # target-level XML. Outside bazel test, no report is requested by default.
    output_dir = os.environ.get("TEST_UNDECLARED_OUTPUTS_DIR", "")
    if output_dir:
        passthrough.extend(["--output_json", os.path.join(output_dir, "quickcheck.json")])

    # The driver's proof API does not apply configured warning settings.
    # Check them using the same selected toolchain before invoking it.
    typecheck_args = argparse.Namespace(
        runtime_library_path = args.runtime_library_path,
        stdout_path = "",
        toolchain = args.toolchain,
        tool = "typecheck_main",
        passthrough = [args.dslx_input_file, "--output_path=" + os.devnull],
    )
    returncode = _tool(typecheck_args)
    if returncode:
        return returncode
    return _driver(argparse.Namespace(
        driver_path = args.driver_path,
        runtime_library_path = args.runtime_library_path,
        stdout_path = "",
        toolchain = args.toolchain,
        subcommand = "prove-quickcheck",
        passthrough = passthrough + list(args.passthrough),
    ))


def _tool(args: argparse.Namespace) -> int:
    toolchain_data = _parse_toolchain_toml(args.toolchain)
    tool_path_root = _toolchain_tool_path(toolchain_data)
    if not tool_path_root:
        raise RuntimeError("Toolchain TOML is missing toolchain.tool_path")
    tool_path = _resolve_runtime_path(os.path.join(tool_path_root, args.tool))
    passthrough = list(args.passthrough)
    extra = _build_extra_args_for_tool(args.tool, toolchain_data)
    if extra:
        passthrough = extra + passthrough

    cmd = [tool_path, *passthrough]
    return _run_subprocess(
        cmd,
        runtime_library_path = args.runtime_library_path,
        stdout_path = args.stdout_path,
    )


def main(argv: List[str]) -> int:
    parser = argparse.ArgumentParser(prog="xlsynth_runner", allow_abbrev=False)
    sub = parser.add_subparsers(dest="mode")

    # No global arguments; subcommands define their own.

    p_driver = sub.add_parser("driver")
    p_driver.add_argument("--driver_path", required=True)
    p_driver.add_argument("--runtime_library_path", default="")
    p_driver.add_argument("--stdout_path", default="")
    p_driver.add_argument("--toolchain", required=True)
    p_driver.add_argument("subcommand")
    p_driver.set_defaults(func=_driver)

    p_quickcheck = sub.add_parser("quickcheck", allow_abbrev=False)
    p_quickcheck.add_argument("--driver_path", required=True)
    p_quickcheck.add_argument("--runtime_library_path", default="")
    p_quickcheck.add_argument("--toolchain", required=True)
    p_quickcheck.add_argument("--dslx_input_file", required=True)
    p_quickcheck.add_argument("--top", default="")
    p_quickcheck.set_defaults(func=_quickcheck)

    p_tool = sub.add_parser("tool")
    p_tool.add_argument("--runtime_library_path", default="")
    p_tool.add_argument("--stdout_path", default="")
    p_tool.add_argument("--toolchain", required=True)
    p_tool.add_argument("tool")
    p_tool.set_defaults(func=_tool)

    # We intentionally use parse_known_args so that only flags defined on the selected
    # subparser are consumed here. All remaining args are treated
    # as passthrough and forwarded verbatim to the underlying tool/driver subcommand.
    args, unknown = parser.parse_known_args(argv[1:])
    if args.mode is None:
        parser.print_usage()
        return 2
    # Treat any unrecognized arguments as passthrough to the underlying tool/driver subcommand.
    setattr(args, "passthrough", unknown)
    return int(args.func(args))


if __name__ == "__main__":
    sys.exit(main(sys.argv))
    """
