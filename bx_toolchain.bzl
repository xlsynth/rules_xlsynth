# SPDX-License-Identifier: Apache-2.0

"""Shared action setup for BX and block IR rules."""

load("@bazel_skylib//lib:shell.bzl", "shell")
load(":xls_toolchain.bzl", "declare_xls_toolchain_toml", "driver_release_version", "get_driver_artifact_inputs")

_COMMAND_MINIMUM_VERSIONS = {
    "block2sv": (0, 69, 0),
    "bx-prove-invariant": (0, 82, 0),
    "bx-prove-quickcheck": (0, 82, 0),
    "bx-test": (0, 82, 0),
    # Both commands first accepted --warnings-as-errors in 0.81.0.
    "bx2gv": (0, 81, 0),
    "bx2ir": (0, 81, 0),
}

def require_bx_toolchain(toolchain, command):
    """Rejects a known release pin that predates the driver command.

    Args:
      toolchain: Selected XLS toolchain.
      command: Driver subcommand to check.
    """
    pin = getattr(toolchain, "xlsynth_crate_pin", None)
    version = driver_release_version(pin)
    minimum = _COMMAND_MINIMUM_VERSIONS[command]
    if version != None and version < minimum:
        fail("{} needs xlsynth-driver {}.{}.{} or later, but the selected bundle pins {}. Select a newer bundle with xls_bundle or register it as the workspace toolchain.".format(
            command,
            minimum[0],
            minimum[1],
            minimum[2],
            pin.value,
        ))

def bx_runtime_env(library_path):
    """Sets the dynamic library search path on Linux and macOS."""
    return {"LD_LIBRARY_PATH": library_path, "DYLD_LIBRARY_PATH": library_path}

def bx_runtime_exports(library_path):
    """Returns shell commands prepending the runtime to configured loader paths."""
    return [
        "export " + name + "=" + value + '"${' + name + ":+:$" + name + '}"'
        for name, value in bx_runtime_env(library_path).items()
    ]

def _shell_execroot_path(path):
    return '"$execroot/"' + shell.quote(path)

def run_bx_driver(
        ctx,
        toolchain,
        *,
        command,
        inputs,
        arguments,
        output,
        mnemonic,
        output_flag = None,
        dslx_path = None,
        path_arguments = {},
        working_directory = None):
    """Runs a BX or block IR driver command to produce one artifact.

    Args:
      ctx: Rule context.
      toolchain: Selected XLS toolchain.
      command: Driver subcommand to run.
      inputs: Design inputs to declare on the action.
      arguments: Arguments to pass to the subcommand.
      output: Declared output file.
      mnemonic: Bazel action mnemonic.
      output_flag: Optional driver flag for writing to a file. Otherwise capture stdout.
      dslx_path: Optional list of DSLX and BX import roots relative to the working directory.
      path_arguments: Driver options mapped to input files in the execroot.
      working_directory: Optional directory relative to the execroot for import resolution.
    """
    toolchain_file = declare_xls_toolchain_toml(ctx, name = command, toolchain = toolchain, dslx_path = dslx_path)
    inputs = inputs + [toolchain_file] + get_driver_artifact_inputs(toolchain)
    arguments = [command] + arguments
    files = dict(path_arguments)
    if output_flag:
        files[output_flag] = output

    # Set the loader paths after Bazel's macOS sandbox launcher, which can
    # strip DYLD_LIBRARY_PATH before the action starts.
    script = ["set -e", 'execroot="$PWD"']
    script.extend(bx_runtime_exports(_shell_execroot_path(toolchain.runtime_library_path)))
    script.append("export XLSYNTH_TOOLS=" + _shell_execroot_path(toolchain.tools_path))
    if working_directory:
        # As in bx_test, prevent implicit runfiles from shadowing declared imports.
        script.append("unset RUNFILES_DIR RUNFILES_MANIFEST_FILE")
        script.append("cd " + _shell_execroot_path(working_directory))
    driver = " ".join([
        "exec",
        _shell_execroot_path(toolchain.driver_path),
        "--toolchain=" + _shell_execroot_path(toolchain_file.path),
        '"$@"',
    ] + [flag + "=" + _shell_execroot_path(file.path) for flag, file in files.items()])
    if not output_flag:
        driver += " > " + _shell_execroot_path(output.path)
    script.append(driver)
    ctx.actions.run_shell(
        inputs = inputs,
        outputs = [output],
        arguments = arguments,
        command = "\n".join(script),
        use_default_shell_env = True,
        mnemonic = mnemonic,
    )
