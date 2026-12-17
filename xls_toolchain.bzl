"""Defines XLS artifact bundles, registered toolchains, and action helpers."""

load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("@bazel_tools//tools/cpp:toolchain_utils.bzl", "find_cpp_toolchain", "use_cpp_toolchain")
load("@rules_cc//cc:defs.bzl", "CcInfo", "cc_common")

_XLS_TOOLCHAIN_TYPE = "//:toolchain_type"
_TRI_STATE_VALUES = ["", "true", "false"]
_ALPHANUMERIC_CHARACTERS = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
_GIT_REVISION_CHARACTERS = "0123456789abcdefABCDEF"
_RELEASE_TAG_CHARACTERS = _ALPHANUMERIC_CHARACTERS + ".+-"

XlsArtifactBundleInfo = provider(
    doc = "Versioned or local XLS bundle artifacts materialized by the module extension.",
    fields = {
        "artifact_inputs": "Declared files that must be present for actions using the bundle.",
        "bx_stdlib": "Optional BX stdlib tree exported by this bundle's driver.",
        "driver": "The xlsynth-driver binary.",
        "driver_supports_sv_enum_case_naming_policy": "Whether the driver accepts --sv_enum_case_naming_policy.",
        "driver_supports_sv_struct_field_ordering": "Whether the driver accepts --sv_struct_field_ordering.",
        "dslx_stdlib": "The DSLX stdlib root tree artifact.",
        "dslx_stdlib_path": "Directory path containing the DSLX stdlib sources.",
        "libxls": "The libxls shared library file.",
        "lean": "Optional Lean bundle for proof rules.",
        "runtime_files": "Declared runtime files needed to load libxls.",
        "runtime_library_path": "Directory containing libxls for runtime loading.",
        "resolved_identity": "Machine-readable resolved producer identity manifest, when requested.",
        "tools_root": "The XLS tool root tree artifact.",
        "tools_path": "Directory path containing the XLS tool binaries.",
        "xls_pin": "Optional declared XLS producer metadata, normalized when its bundle is selected.",
        "xlsynth_crate_pin": "Optional declared XLSynth producer metadata, normalized when its bundle is selected.",
    },
)

LeanInstallationInfo = provider(
    doc = "Lean distribution materialized as a declared tree artifact.",
    fields = {
        "root": "Distribution root tree artifact.",
        "version": "Exact configured Lean release version.",
    },
)

_XlsynthDriverBinaryInfo = provider(
    doc = "Generated xlsynth-driver artifact and its trusted producer identity, when requested.",
    fields = {
        "driver": "The generated xlsynth-driver binary.",
        "resolved_identity": "Driver-validated producer identity sidecar.",
        "runtime_label": "Runtime target whose artifacts were used to materialize the driver.",
    },
)

XlsRuntimeSurfaceInfo = provider(
    doc = "Runtime-only XLS surface materialized by the module extension.",
    fields = {
        "artifact_inputs": "Declared files needed by runtime-only XLS consumers.",
        "dslx_stdlib": "The DSLX stdlib root tree artifact.",
        "dslx_stdlib_path": "Directory path containing the DSLX stdlib sources.",
        "libxls": "The libxls shared library file.",
        "runtime_files": "Declared runtime files needed to load libxls.",
        "runtime_library_path": "Directory containing libxls for runtime loading.",
        "tools_root": "One XLS tool artifact from the selected tools root.",
        "tools_path": "Directory path containing the XLS tool binaries.",
    },
)

def _split_nonempty(value, separator):
    if not value:
        return []
    items = []
    for item in value.split(separator):
        stripped = item.strip()
        if stripped:
            items.append(stripped)
    return items

def _validate_tri_state(value, label):
    if value not in _TRI_STATE_VALUES:
        fail("{} must be one of {}".format(label, _TRI_STATE_VALUES))
    return value

def _validate_xls_release_tag(release_tag):
    """Rejects XLS release tags outside the existing semantic-release grammar."""
    release_parts = release_tag[1:].split("-", 1)
    version_parts = release_parts[0].split(".")
    valid = len(version_parts) == 3
    for component in version_parts:
        if not component:
            valid = False
        for index in range(len(component)):
            if component[index] not in "0123456789":
                valid = False
    if len(release_parts) == 2:
        suffix = release_parts[1]
        if not suffix:
            valid = False
        for index in range(len(suffix)):
            if suffix[index] not in "0123456789":
                valid = False
    if not valid:
        fail("Expected XLS semantic release tag, got: {}".format(release_tag))

def _declared_producer_pin(version, git_revision, label, require_xls_release = False):
    """Returns a canonical configured producer pin without authenticating artifacts."""
    if version and git_revision:
        fail("{} accepts either a release tag or a Git revision, not both".format(label))
    elif version:
        normalized = version if version.startswith("v") else "v" + version
        if len(normalized) < 2 or normalized[1] not in _ALPHANUMERIC_CHARACTERS:
            fail("Expected release tag, got: {}".format(version))
        for index in range(1, len(normalized)):
            if normalized[index] not in _RELEASE_TAG_CHARACTERS:
                fail("Expected release tag, got: {}".format(version))
        if require_xls_release:
            _validate_xls_release_tag(normalized)
        pin = struct(kind = "release_tag", value = normalized)
    elif git_revision:
        if len(git_revision) != 40:
            fail("Expected exact 40-character Git revision, got: {}".format(git_revision))
        for index in range(len(git_revision)):
            if git_revision[index] not in _GIT_REVISION_CHARACTERS:
                fail("Expected exact 40-character Git revision, got: {}".format(git_revision))
        pin = struct(kind = "git_revision", value = git_revision.lower())
    else:
        pin = None
    return pin

def driver_release_version(pin):
    """Returns the numeric version tuple for a driver release pin, or None."""
    if pin == None or pin.kind != "release_tag":
        return None
    parts = pin.value.removeprefix("v").split("+", 1)[0].split("-", 1)[0].split(".")
    if len(parts) != 3 or not all([part.isdigit() for part in parts]):
        return None
    return (int(parts[0]), int(parts[1]), int(parts[2]))

def normalize_selected_producer_pin(pin, label, require_xls_release = False):
    """Canonicalizes optional producer metadata from external Bazel providers."""
    if pin == None:
        normalized = None
    elif not hasattr(pin, "kind") or not hasattr(pin, "value"):
        fail("{} must provide kind and value fields".format(label))
    elif type(pin.value) != "string" or not pin.value:
        fail("{} must provide a nonempty string value".format(label))
    elif pin.kind == "release_tag":
        normalized = _declared_producer_pin(
            pin.value,
            "",
            label,
            require_xls_release = require_xls_release,
        )
    elif pin.kind == "git_revision":
        normalized = _declared_producer_pin(
            "",
            pin.value,
            label,
            require_xls_release = require_xls_release,
        )
    else:
        fail("{} must use release_tag or git_revision, got: {}".format(label, pin.kind))
    return normalized

def _single_artifact(target, label):
    files = target[DefaultInfo].files.to_list()
    if len(files) != 1:
        fail("{} must provide exactly one artifact, got {}".format(label, len(files)))
    return files[0]

def _single_directory_artifact(target, label):
    files = target[DefaultInfo].files.to_list()
    if len(files) != 1:
        fail("{} must provide exactly one directory artifact, got {}".format(label, len(files)))
    artifact = files[0]
    if not artifact.is_directory:
        fail("{} must provide a directory artifact".format(label))
    return artifact

def _artifact_directory(files, label):
    if not files:
        fail("{} must provide at least one artifact".format(label))
    dirname = files[0].dirname
    for file in files[1:]:
        if file.dirname != dirname:
            fail("{} artifacts must share one directory; got {} and {}".format(label, dirname, file.dirname))
    return dirname

def _bundle_struct_from_provider(bundle):
    return struct(
        artifact_inputs = bundle.artifact_inputs,
        bx_stdlib = getattr(bundle, "bx_stdlib", None),
        driver = bundle.driver,
        driver_path = bundle.driver.path,
        driver_supports_sv_enum_case_naming_policy = bundle.driver_supports_sv_enum_case_naming_policy,
        driver_supports_sv_struct_field_ordering = bundle.driver_supports_sv_struct_field_ordering,
        dslx_stdlib = bundle.dslx_stdlib,
        dslx_stdlib_path = bundle.dslx_stdlib_path,
        libxls = bundle.libxls,
        lean = getattr(bundle, "lean", None),
        runtime_files = bundle.runtime_files,
        runtime_library_path = bundle.runtime_library_path,
        resolved_identity = bundle.resolved_identity,
        tools_root = bundle.tools_root,
        tools_path = bundle.tools_path,
        xls_pin = normalize_selected_producer_pin(
            getattr(bundle, "xls_pin", None),
            "XLS pin",
            require_xls_release = True,
        ),
        xlsynth_crate_pin = normalize_selected_producer_pin(
            getattr(bundle, "xlsynth_crate_pin", None),
            "XLSynth crate pin",
        ),
    )

def _runtime_struct_from_provider(runtime):
    return struct(
        artifact_inputs = runtime.artifact_inputs,
        dslx_stdlib = runtime.dslx_stdlib,
        dslx_stdlib_path = runtime.dslx_stdlib_path,
        libxls = runtime.libxls,
        runtime_files = runtime.runtime_files,
        runtime_library_path = runtime.runtime_library_path,
        tools_root = runtime.tools_root,
        tools_path = runtime.tools_path,
    )

def _toolchain_with_semantics(artifact_selection, ctx):
    use_system_verilog = _validate_tri_state(
        ctx.attr._use_system_verilog_flag[BuildSettingInfo].value,
        "@rules_xlsynth//config:use_system_verilog",
    )
    add_invariant_assertions = _validate_tri_state(
        ctx.attr._add_invariant_assertions_flag[BuildSettingInfo].value,
        "@rules_xlsynth//config:add_invariant_assertions",
    )
    return platform_common.ToolchainInfo(
        artifact_inputs = artifact_selection.artifact_inputs,
        bx_stdlib = artifact_selection.bx_stdlib,
        driver = artifact_selection.driver,
        driver_path = artifact_selection.driver_path,
        tools_root = artifact_selection.tools_root,
        tools_path = artifact_selection.tools_path,
        dslx_stdlib = artifact_selection.dslx_stdlib,
        dslx_stdlib_path = artifact_selection.dslx_stdlib_path,
        libxls = artifact_selection.libxls,
        lean = artifact_selection.lean,
        runtime_files = artifact_selection.runtime_files,
        runtime_library_path = artifact_selection.runtime_library_path,
        resolved_identity = artifact_selection.resolved_identity,
        xls_pin = artifact_selection.xls_pin,
        xlsynth_crate_pin = artifact_selection.xlsynth_crate_pin,
        driver_supports_sv_enum_case_naming_policy = artifact_selection.driver_supports_sv_enum_case_naming_policy,
        driver_supports_sv_struct_field_ordering = artifact_selection.driver_supports_sv_struct_field_ordering,
        dslx_path = _split_nonempty(ctx.attr._dslx_path_flag[BuildSettingInfo].value, ":"),
        enable_warnings = _split_nonempty(ctx.attr._enable_warnings_flag[BuildSettingInfo].value, ","),
        disable_warnings = _split_nonempty(ctx.attr._disable_warnings_flag[BuildSettingInfo].value, ","),
        gate_format = ctx.attr._gate_format_flag[BuildSettingInfo].value,
        assert_format = ctx.attr._assert_format_flag[BuildSettingInfo].value,
        use_system_verilog = use_system_verilog,
        add_invariant_assertions = add_invariant_assertions,
    )

def _xls_toolchain_impl(ctx):
    artifact_selection = _bundle_struct_from_provider(ctx.attr.bundle[XlsArtifactBundleInfo])
    return [_toolchain_with_semantics(artifact_selection, ctx)]

xls_toolchain = rule(
    implementation = _xls_toolchain_impl,
    attrs = {
        "bundle": attr.label(mandatory = True, providers = [XlsArtifactBundleInfo]),
        "_dslx_path_flag": attr.label(default = "//config:dslx_path"),
        "_enable_warnings_flag": attr.label(default = "//config:enable_warnings"),
        "_disable_warnings_flag": attr.label(default = "//config:disable_warnings"),
        "_gate_format_flag": attr.label(default = "//config:gate_format"),
        "_assert_format_flag": attr.label(default = "//config:assert_format"),
        "_use_system_verilog_flag": attr.label(default = "//config:use_system_verilog"),
        "_add_invariant_assertions_flag": attr.label(default = "//config:add_invariant_assertions"),
    },
)

def _dedupe_artifacts(artifacts):
    deduped = []
    for artifact in artifacts:
        if artifact not in deduped:
            deduped.append(artifact)
    return deduped

def _xls_runtime_surface_impl(ctx):
    tool_files = ctx.attr.tools_root[DefaultInfo].files.to_list()
    dslx_stdlib = _single_directory_artifact(ctx.attr.dslx_stdlib, "dslx_stdlib")
    libxls = _single_artifact(ctx.attr.libxls, "libxls")
    runtime_files = _dedupe_artifacts(ctx.files.runtime_files)
    artifact_inputs = _dedupe_artifacts(tool_files + [dslx_stdlib] + runtime_files)
    tools_path = _artifact_directory(tool_files, "tools_root")
    return [
        XlsRuntimeSurfaceInfo(
            artifact_inputs = artifact_inputs,
            dslx_stdlib = dslx_stdlib,
            dslx_stdlib_path = dslx_stdlib.path,
            libxls = libxls,
            runtime_files = runtime_files,
            runtime_library_path = libxls.dirname,
            tools_root = tool_files[0],
            tools_path = tools_path,
        ),
        DefaultInfo(files = depset(direct = artifact_inputs)),
    ]

xls_runtime_surface = rule(
    implementation = _xls_runtime_surface_impl,
    attrs = {
        "dslx_stdlib": attr.label(mandatory = True),
        "libxls": attr.label(allow_files = True, mandatory = True),
        "runtime_files": attr.label_list(allow_files = True),
        "tools_root": attr.label(mandatory = True),
    },
)

def _validate_trusted_identity_binding(ctx, resolved_identity):
    driver_label = ctx.label
    runtime_label = ctx.attr.runtime.label
    identity_label = ctx.attr.resolved_identity.label
    toolchain_repository = driver_label.repo_name
    runtime_repository = runtime_label.repo_name
    identity_repository = identity_label.repo_name

    if ctx.attr.artifact_source != "download_only":
        fail("trusted resolved identity requires artifact_source=download_only")
    if (
        not toolchain_repository or
        "+" not in toolchain_repository or
        not toolchain_repository.endswith("_toolchain")
    ):
        fail(
            "trusted resolved identity requires an extension-generated " +
            "*_toolchain repository",
        )
    expected_runtime_repository = toolchain_repository[:-len("_toolchain")] + "_runtime"
    if runtime_repository != expected_runtime_repository:
        fail(
            "trusted resolved identity requires the runtime repository paired " +
            "with the extension-generated toolchain repository",
        )
    if identity_repository != runtime_repository:
        fail(
            "trusted resolved identity must come from the same extension-generated " +
            "runtime repository as the selected runtime",
        )
    if driver_label.package != "" or driver_label.name != "xlsynth-driver":
        fail("trusted resolved identity requires the generated //:xlsynth-driver target")
    if runtime_label.package != "" or runtime_label.name != "runtime":
        fail("trusted resolved identity requires the generated runtime //:runtime target")
    if identity_label.package != "" or identity_label.name != "resolved_identity_for_toolchain":
        fail(
            "trusted resolved identity requires the generated " +
            "runtime //:resolved_identity_for_toolchain target",
        )
    if resolved_identity.basename != "resolved_identity.json":
        fail("trusted resolved identity source must be named resolved_identity.json")

def _xlsynth_driver_binary_impl(ctx):
    runtime = _runtime_struct_from_provider(ctx.attr.runtime[XlsRuntimeSurfaceInfo])
    output = ctx.actions.declare_file(ctx.label.name)
    resolved_identity = ctx.file.resolved_identity
    if resolved_identity:
        _validate_trusted_identity_binding(ctx, resolved_identity)
    identity_output = (
        ctx.actions.declare_file(ctx.label.name + ".resolved_identity.json") if resolved_identity else None
    )
    if ctx.file.host_driver_provenance and not ctx.file.host_driver:
        fail("host_driver_provenance requires host_driver")
    host_driver_inputs = (
        [ctx.file.host_driver, ctx.file.host_driver_provenance] if ctx.file.host_driver_provenance else [ctx.file.host_driver] if ctx.file.host_driver else []
    )
    identity_inputs = [resolved_identity] if resolved_identity else []
    action_inputs = _dedupe_artifacts(
        [ctx.file._materializer, runtime.libxls, runtime.dslx_stdlib] +
        host_driver_inputs +
        identity_inputs +
        runtime.runtime_files,
    )
    action_outputs = [output] + ([identity_output] if identity_output else [])
    action_env = {"PATH": ctx.attr.action_path}
    if ctx.attr.action_ld_library_path:
        action_env["LD_LIBRARY_PATH"] = ctx.attr.action_ld_library_path
    if ctx.attr.action_library_path:
        action_env["LIBRARY_PATH"] = ctx.attr.action_library_path
    if ctx.attr.action_dyld_library_path:
        action_env["DYLD_LIBRARY_PATH"] = ctx.attr.action_dyld_library_path
    if ctx.attr.action_home:
        action_env["HOME"] = ctx.attr.action_home
    if ctx.attr.action_cargo_home:
        action_env["CARGO_HOME"] = ctx.attr.action_cargo_home
    if ctx.attr.action_rustup_home:
        action_env["RUSTUP_HOME"] = ctx.attr.action_rustup_home
    ctx.actions.run_shell(
        inputs = action_inputs,
        outputs = action_outputs,
        arguments = [
            ctx.file._materializer.path,
            output.path,
            runtime.libxls.path,
            runtime.dslx_stdlib.path,
            ctx.attr.artifact_source,
            ctx.attr.xlsynth_driver_version,
            ctx.attr.xlsynth_driver_git_revision,
            ctx.attr.installed_driver_root_prefix,
            ctx.attr.local_driver_path,
            ctx.attr.rustup_path,
            ctx.file.host_driver.path if ctx.file.host_driver else "",
            resolved_identity.path if resolved_identity else "",
            identity_output.path if identity_output else "",
            "true" if ctx.attr.allow_xls_pin_mismatch else "false",
        ],
        command = """
            set -euo pipefail
            script="$1"
            output="$2"
            runtime_libxls="$3"
            runtime_stdlib="$4"
            artifact_source="$5"
            driver_version="$6"
            driver_git_revision="$7"
            installed_driver_root_prefix="$8"
            local_driver_path="$9"
            rustup_path="${10}"
            host_driver="${11}"
            resolved_identity_input="${12}"
            resolved_identity_output="${13}"
            allow_xls_pin_mismatch="${14}"

            work="${TMPDIR:-/tmp}/rules_xlsynth_driver_${RANDOM}"
            rm -rf "$work"
            mkdir -p "$work"
            trap 'rm -rf "$work"' EXIT

            command=(
                python3
                "$script"
                --repo-root "$work"
                --artifact-source "$artifact_source"
                --surface toolchain
                --driver-output "$output"
                --driver-runtime-libxls "$runtime_libxls"
                --driver-runtime-stdlib "$runtime_stdlib"
            )
            if [[ -n "$driver_version" ]]; then
                command+=(--xlsynth-driver-version "$driver_version")
            fi
            if [[ -n "$driver_git_revision" ]]; then
                command+=(--xlsynth-driver-git-revision "$driver_git_revision")
            fi
            if [[ -n "$installed_driver_root_prefix" ]]; then
                command+=(--installed-driver-root-prefix "$installed_driver_root_prefix")
            fi
            if [[ -n "$local_driver_path" ]]; then
                command+=(--local-driver-path "$local_driver_path")
            fi
            if [[ -n "$host_driver" ]]; then
                command+=(--driver-input "$host_driver")
            fi
            if [[ -n "$rustup_path" ]]; then
                command+=(--rustup-path "$rustup_path")
            fi
            if [[ -n "$resolved_identity_input" ]]; then
                command+=(
                    --driver-resolved-identity-input "$resolved_identity_input"
                    --driver-resolved-identity-output "$resolved_identity_output"
                )
                if [[ "$allow_xls_pin_mismatch" == "true" ]]; then
                    command+=(--allow-xls-pin-mismatch)
                fi
            fi
            "${command[@]}"
        """,
        env = action_env,
        progress_message = "Materializing xlsynth-driver for {}".format(ctx.label),
        mnemonic = "XlsynthDriverBinary",
    )
    return [
        _XlsynthDriverBinaryInfo(
            driver = output,
            resolved_identity = identity_output,
            runtime_label = ctx.attr.runtime.label,
        ),
        DefaultInfo(
            files = depset(direct = [output]),
            executable = output,
        ),
    ]

xlsynth_driver_binary = rule(
    implementation = _xlsynth_driver_binary_impl,
    attrs = {
        "action_cargo_home": attr.string(),
        "action_dyld_library_path": attr.string(),
        "action_home": attr.string(),
        "action_ld_library_path": attr.string(),
        "action_library_path": attr.string(),
        "action_path": attr.string(mandatory = True),
        "action_rustup_home": attr.string(),
        "allow_xls_pin_mismatch": attr.bool(),
        "artifact_source": attr.string(mandatory = True),
        "host_driver": attr.label(allow_single_file = True),
        "host_driver_provenance": attr.label(allow_single_file = True),
        "installed_driver_root_prefix": attr.string(),
        "local_driver_path": attr.string(),
        "resolved_identity": attr.label(allow_single_file = True),
        "runtime": attr.label(mandatory = True, providers = [XlsRuntimeSurfaceInfo]),
        "rustup_path": attr.string(),
        "xlsynth_driver_version": attr.string(),
        "xlsynth_driver_git_revision": attr.string(),
        "_materializer": attr.label(
            default = Label("//:materialize_xls_bundle.py"),
            allow_single_file = True,
        ),
    },
    executable = True,
)

def _xls_lean_installation_impl(ctx):
    prefix = "/".join([
        part
        for part in [ctx.label.workspace_root, ctx.label.package, ctx.attr.host_root.strip("/")]
        if part
    ]) + "/"
    entries = []
    for artifact in sorted(ctx.files.host_files, key = lambda file: file.path):
        if not artifact.path.startswith(prefix):
            fail("Lean host artifact {} is outside {}".format(artifact.path, prefix))
        entries.append({
            "relative": artifact.path[len(prefix):],
            "source": artifact.path,
        })
    manifest = ctx.actions.declare_file(ctx.label.name + ".manifest.json")
    ctx.actions.write(
        output = manifest,
        content = json.encode({
            "entries": entries,
            "source": ctx.attr.source_description,
            "version": ctx.attr.version,
        }) + "\n",
    )
    root = ctx.actions.declare_directory(ctx.label.name + "_distribution")
    ctx.actions.run_shell(
        inputs = ctx.files.host_files + [manifest, ctx.file._materializer],
        outputs = [root],
        arguments = [ctx.file._materializer.path, manifest.path, root.path],
        command = 'python3 "$1" --manifest "$2" --output "$3"',
        env = {"PATH": "/usr/bin:/bin"},
        progress_message = "Materializing Lean {}".format(ctx.attr.version),
        mnemonic = "XlsynthLeanInstallation",
    )
    return [
        LeanInstallationInfo(root = root, version = ctx.attr.version),
        DefaultInfo(files = depset([root])),
    ]

xls_lean_installation = rule(
    doc = "Internal materialization rule for a Lean distribution.",
    implementation = _xls_lean_installation_impl,
    attrs = {
        "host_files": attr.label(allow_files = True, mandatory = True),
        "host_root": attr.string(mandatory = True),
        "source_description": attr.string(mandatory = True),
        "version": attr.string(mandatory = True),
        "_materializer": attr.label(
            default = Label("//:materialize_lean_installation.py"),
            allow_single_file = True,
        ),
    },
)

def _declare_bx_stdlib(ctx, driver, runtime, pin):
    version = driver_release_version(pin)
    if version != None and version < (0, 92, 0):
        return None

    # Keep this tree out of DefaultInfo and artifact_inputs: only actions
    # reading BX sources should request the export. Local and Git drivers
    # have no release number, so check their capabilities in the same action.
    stdlib = ctx.actions.declare_directory(ctx.label.name + ".bx_stdlib")
    ctx.actions.run_shell(
        inputs = _dedupe_artifacts([driver, runtime.libxls] + runtime.runtime_files),
        outputs = [stdlib],
        arguments = [
            driver.path,
            stdlib.path,
            runtime.runtime_library_path,
            "probe" if version == None else "export",
        ],
        command = """
            set -eu
            driver="$PWD/$1"
            output="$2"
            export LD_LIBRARY_PATH="$PWD/$3${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
            export DYLD_LIBRARY_PATH="$PWD/$3${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
            if [[ "$4" == probe ]]; then
                help=$("$driver" --help)
                if [[ "$help" != *export-bx-stdlib* ]]; then
                    mkdir -p "$output"
                    exit 0
                fi
            fi
            exec "$driver" export-bx-stdlib --output-dir "$output"
        """,
        use_default_shell_env = True,
        mnemonic = "BxExportStdlib",
        progress_message = "Exporting BX standard library for {}".format(ctx.label),
    )
    return stdlib

def _xls_bundle_impl(ctx):
    runtime = _runtime_struct_from_provider(ctx.attr.runtime[XlsRuntimeSurfaceInfo])
    driver = _single_artifact(ctx.attr.driver, "driver")
    driver_identity = (
        ctx.attr.driver[_XlsynthDriverBinaryInfo] if _XlsynthDriverBinaryInfo in ctx.attr.driver else None
    )
    if driver_identity != None and driver_identity.resolved_identity:
        if driver_identity.runtime_label != ctx.attr.runtime.label:
            fail("identity-bearing xlsynth_driver_binary requires its matching runtime")
    resolved_identity = driver_identity.resolved_identity if driver_identity != None else None
    artifact_inputs = _dedupe_artifacts(runtime.artifact_inputs + [driver])
    if resolved_identity:
        artifact_inputs = _dedupe_artifacts(artifact_inputs + [resolved_identity])
    driver_pin = _declared_producer_pin(
        ctx.attr.xlsynth_driver_version,
        ctx.attr.xlsynth_driver_git_revision,
        "XLSynth crate pin",
    )
    return [
        XlsArtifactBundleInfo(
            artifact_inputs = artifact_inputs,
            bx_stdlib = _declare_bx_stdlib(ctx, driver, runtime, driver_pin),
            driver = driver,
            driver_supports_sv_enum_case_naming_policy = ctx.attr.driver_supports_sv_enum_case_naming_policy,
            driver_supports_sv_struct_field_ordering = ctx.attr.driver_supports_sv_struct_field_ordering,
            dslx_stdlib = runtime.dslx_stdlib,
            dslx_stdlib_path = runtime.dslx_stdlib_path,
            libxls = runtime.libxls,
            lean = ctx.attr.lean[LeanInstallationInfo] if ctx.attr.lean else None,
            runtime_files = runtime.runtime_files,
            runtime_library_path = runtime.runtime_library_path,
            resolved_identity = resolved_identity,
            tools_root = runtime.tools_root,
            tools_path = runtime.tools_path,
            xls_pin = _declared_producer_pin(
                ctx.attr.xls_version,
                ctx.attr.xls_git_revision,
                "XLS pin",
                require_xls_release = True,
            ),
            xlsynth_crate_pin = driver_pin,
        ),
        DefaultInfo(files = depset(direct = artifact_inputs)),
    ]

xls_bundle = rule(
    implementation = _xls_bundle_impl,
    attrs = {
        "driver": attr.label(allow_files = True, mandatory = True),
        "driver_supports_sv_enum_case_naming_policy": attr.bool(default = False),
        "driver_supports_sv_struct_field_ordering": attr.bool(default = False),
        "lean": attr.label(providers = [LeanInstallationInfo]),
        "runtime": attr.label(mandatory = True, providers = [XlsRuntimeSurfaceInfo]),
        "xls_git_revision": attr.string(),
        "xls_version": attr.string(),
        "xlsynth_driver_git_revision": attr.string(),
        "xlsynth_driver_version": attr.string(),
    },
)

def get_xls_toolchain(ctx):
    return ctx.toolchains[_XLS_TOOLCHAIN_TYPE]

def _require_common_toolchain(toolchain):
    if not toolchain.tools_path:
        fail("rules_xlsynth requires a configured XLS tools root")
    if not toolchain.dslx_stdlib_path:
        fail("rules_xlsynth requires a configured DSLX stdlib root")

def _merge_toolchain_with_bundle(toolchain, bundle):
    artifact_selection = _bundle_struct_from_provider(bundle)
    return struct(
        artifact_inputs = artifact_selection.artifact_inputs,
        bx_stdlib = artifact_selection.bx_stdlib,
        driver = artifact_selection.driver,
        driver_path = artifact_selection.driver_path,
        driver_supports_sv_enum_case_naming_policy = artifact_selection.driver_supports_sv_enum_case_naming_policy,
        driver_supports_sv_struct_field_ordering = artifact_selection.driver_supports_sv_struct_field_ordering,
        dslx_stdlib = artifact_selection.dslx_stdlib,
        dslx_stdlib_path = artifact_selection.dslx_stdlib_path,
        libxls = artifact_selection.libxls,
        lean = artifact_selection.lean,
        runtime_files = artifact_selection.runtime_files,
        runtime_library_path = artifact_selection.runtime_library_path,
        resolved_identity = artifact_selection.resolved_identity,
        tools_root = artifact_selection.tools_root,
        tools_path = artifact_selection.tools_path,
        xls_pin = artifact_selection.xls_pin,
        xlsynth_crate_pin = artifact_selection.xlsynth_crate_pin,
        dslx_path = toolchain.dslx_path,
        enable_warnings = toolchain.enable_warnings,
        disable_warnings = toolchain.disable_warnings,
        gate_format = toolchain.gate_format,
        assert_format = toolchain.assert_format,
        use_system_verilog = toolchain.use_system_verilog,
        add_invariant_assertions = toolchain.add_invariant_assertions,
    )

def require_driver_toolchain(ctx):
    """Returns the selected driver-capable XLS toolchain.

    Args:
      ctx: Rule context with XLS toolchain access.

    Returns:
      The selected XLS toolchain.
    """
    toolchain = get_xls_toolchain(ctx)
    if not toolchain.driver_path:
        fail("rules_xlsynth requires a configured xlsynth-driver")
    _require_common_toolchain(toolchain)
    return toolchain

def require_lean_toolchain(ctx):
    """Requires a driver and Lean installation for an equivalence test.

    Args:
      ctx: Rule context with XLS toolchain access.

    Returns:
      The selected toolchain, including its Lean distribution.
    """
    toolchain = get_selected_driver_toolchain(ctx)
    if getattr(toolchain, "lean", None) == None:
        fail("{} requires Lean configuration on the selected xls.toolchain".format(ctx.label))
    return toolchain

def require_tools_toolchain(ctx):
    toolchain = get_xls_toolchain(ctx)
    _require_common_toolchain(toolchain)
    return toolchain

def get_selected_tools_toolchain(ctx):
    toolchain = require_tools_toolchain(ctx)
    if hasattr(ctx.attr, "xls_bundle") and ctx.attr.xls_bundle:
        return _merge_toolchain_with_bundle(toolchain, ctx.attr.xls_bundle[XlsArtifactBundleInfo])
    return toolchain

def get_selected_driver_toolchain(ctx):
    toolchain = get_selected_tools_toolchain(ctx)
    if not toolchain.driver_path:
        fail("rules_xlsynth requires a configured xlsynth-driver")
    return toolchain

def _toml_quote(value):
    return "\"{}\"".format(value.replace("\\", "\\\\").replace("\"", "\\\""))

def _toml_array(values):
    return "[{}]".format(", ".join([_toml_quote(value) for value in values]))

def _resolve_tri_state(default_value, override_value):
    if override_value == "":
        return default_value
    return override_value

def declare_xls_toolchain_toml(
        ctx,
        *,
        name,
        toolchain = None,
        dslx_path = None,
        additional_disable_warnings = [],
        gate_format = None,
        assert_format = None,
        use_system_verilog = "",
        add_invariant_assertions = "",
        array_index_bounds_checking = ""):
    """Declares a toolchain TOML file for the selected XLS bundle.

    Args:
      ctx: Rule context used to declare the output.
      name: Stable output-name component.
      toolchain: Optional already-selected XLS toolchain.
      dslx_path: Optional list of DSLX import roots for this invocation.
      additional_disable_warnings: DSLX warning suppressions to add for this invocation.
      gate_format: Optional codegen gate format override.
      assert_format: Optional codegen assertion format override.
      use_system_verilog: Optional tri-state SystemVerilog override.
      add_invariant_assertions: Optional tri-state invariant assertion override.
      array_index_bounds_checking: Optional array-bounds-checking override.

    Returns:
      The declared toolchain TOML file.
    """
    resolved_toolchain = require_tools_toolchain(ctx) if toolchain == None else toolchain

    resolved_dslx_path = resolved_toolchain.dslx_path if dslx_path == None else dslx_path
    resolved_disable_warnings = resolved_toolchain.disable_warnings + additional_disable_warnings
    resolved_use_system_verilog = _resolve_tri_state(resolved_toolchain.use_system_verilog, use_system_verilog)
    resolved_add_invariant_assertions = _resolve_tri_state(resolved_toolchain.add_invariant_assertions, add_invariant_assertions)
    resolved_gate_format = resolved_toolchain.gate_format if gate_format == None else gate_format
    resolved_assert_format = resolved_toolchain.assert_format if assert_format == None else assert_format

    lines = [
        "[toolchain]",
        "tool_path = {}".format(_toml_quote(resolved_toolchain.tools_path)),
        "",
        "[toolchain.dslx]",
        "dslx_stdlib_path = {}".format(_toml_quote(resolved_toolchain.dslx_stdlib_path)),
        "dslx_path = {}".format(_toml_array(resolved_dslx_path)),
        "enable_warnings = {}".format(_toml_array(resolved_toolchain.enable_warnings)),
        "disable_warnings = {}".format(_toml_array(resolved_disable_warnings)),
    ]
    lines.extend([
        "",
        "[toolchain.codegen]",
    ])
    if resolved_gate_format:
        lines.append("gate_format = {}".format(_toml_quote(resolved_gate_format)))
    if resolved_assert_format:
        lines.append("assert_format = {}".format(_toml_quote(resolved_assert_format)))
    if resolved_use_system_verilog:
        lines.append("use_system_verilog = {}".format(resolved_use_system_verilog))
    if resolved_add_invariant_assertions:
        lines.append("add_invariant_assertions = {}".format(resolved_add_invariant_assertions))
    if array_index_bounds_checking:
        lines.append("array_index_bounds_checking = {}".format(array_index_bounds_checking))

    toolchain_toml = ctx.actions.declare_file("{}_{}.toml".format(ctx.label.name, name))
    ctx.actions.write(
        output = toolchain_toml,
        content = "\n".join(lines) + "\n",
    )
    return toolchain_toml

def get_toolchain_artifact_inputs(toolchain):
    return getattr(toolchain, "artifact_inputs", [])

def _bundle_runtime_inputs(toolchain):
    inputs = []
    dslx_stdlib = getattr(toolchain, "dslx_stdlib", None)
    if dslx_stdlib != None:
        inputs.append(dslx_stdlib)
    for runtime_file in getattr(toolchain, "runtime_files", []):
        if runtime_file not in inputs:
            inputs.append(runtime_file)
    return inputs

def _bundle_tool_input(toolchain, tool_name):
    artifact_inputs = get_toolchain_artifact_inputs(toolchain)
    if not artifact_inputs:
        return None
    matches = [artifact for artifact in artifact_inputs if artifact.basename == tool_name]
    if len(matches) != 1:
        fail("rules_xlsynth toolchain is missing tool artifact {}".format(tool_name))
    return matches[0]

def _bundle_tool_inputs(toolchain, tool_names):
    inputs = []
    for tool_name in tool_names:
        tool_input = _bundle_tool_input(toolchain, tool_name)
        if tool_input not in inputs:
            inputs.append(tool_input)
    return inputs

def get_driver_artifact_inputs(toolchain, tool_names = []):
    driver = getattr(toolchain, "driver", None)
    if driver == None:
        return get_toolchain_artifact_inputs(toolchain)
    return [driver] + _bundle_tool_inputs(toolchain, tool_names) + _bundle_runtime_inputs(toolchain)

def get_tool_artifact_inputs(toolchain, tool_name):
    tool_input = _bundle_tool_input(toolchain, tool_name)
    if tool_input == None:
        return get_toolchain_artifact_inputs(toolchain)
    return [tool_input] + _bundle_runtime_inputs(toolchain)

def _patch_dylib_impl(ctx):
    ctx.actions.run_shell(
        inputs = [ctx.file.src],
        outputs = [ctx.outputs.out],
        command = """
            cp {infile} {outfile}
            install_name_tool -id @rpath/{libname} {outfile}
        """.format(
            infile = ctx.file.src.path,
            outfile = ctx.outputs.out.path,
            libname = ctx.outputs.out.basename,
        ),
        progress_message = "Patching dylib install name",
    )
    return DefaultInfo(files = depset([ctx.outputs.out]))

patch_dylib = rule(
    implementation = _patch_dylib_impl,
    attrs = {
        "src": attr.label(mandatory = True, allow_single_file = True),
        "out": attr.output(),
    },
)

def _copy_flat_files_to_directory_impl(ctx):
    output = ctx.actions.declare_directory(ctx.label.name)
    input_paths = [src.path for src in ctx.files.srcs]
    ctx.actions.run_shell(
        inputs = ctx.files.srcs,
        outputs = [output],
        arguments = [output.path] + input_paths,
        command = """
            set -euo pipefail
            out="$1"
            shift
            mkdir -p "$out"
            for src in "$@"; do
                cp "$src" "$out/$(basename "$src")"
            done
        """,
        progress_message = "Copying files into {}".format(ctx.label),
    )
    return DefaultInfo(files = depset([output]))

copy_flat_files_to_directory = rule(
    implementation = _copy_flat_files_to_directory_impl,
    attrs = {
        "srcs": attr.label_list(allow_files = True, mandatory = True),
    },
)

def _xlsynth_artifact_config_impl(ctx):
    bundle_root = ctx.label.name
    config_output = ctx.actions.declare_file("{}/xlsynth_artifact_config.toml".format(bundle_root))
    dso_output = ctx.actions.declare_file("{}/{}".format(bundle_root, ctx.attr.dso_name))
    stdlib_output = ctx.actions.declare_directory("{}/dslx_stdlib".format(bundle_root))
    dslx_stdlib = _single_directory_artifact(ctx.attr.dslx_stdlib, "dslx_stdlib")
    shared_library = ctx.file.shared_library
    ctx.actions.run_shell(
        inputs = [dslx_stdlib, shared_library],
        outputs = [config_output, dso_output, stdlib_output],
        arguments = [
            shared_library.path,
            dso_output.path,
            dslx_stdlib.path,
            stdlib_output.path,
            config_output.path,
            ctx.attr.dso_name,
        ],
        command = """
            set -euo pipefail
            shared_library="$1"
            dso_output="$2"
            dslx_stdlib="$3"
            stdlib_output="$4"
            config_output="$5"
            dso_name="$6"

            mkdir -p "$(dirname "$dso_output")" "$(dirname "$config_output")" "$stdlib_output"
            cp "$shared_library" "$dso_output"
            cp -R "$dslx_stdlib"/. "$stdlib_output"
            printf 'dso_path = "%s"\\ndslx_stdlib_path = "dslx_stdlib"\\n' \
                "$dso_name" > "$config_output"
        """,
        progress_message = "Packaging xlsynth artifact config for {}".format(ctx.label),
    )
    packaged_files = [config_output, dso_output, stdlib_output]
    return DefaultInfo(
        files = depset([config_output]),
        runfiles = ctx.runfiles(files = packaged_files),
    )

xlsynth_artifact_config = rule(
    implementation = _xlsynth_artifact_config_impl,
    attrs = {
        "dso_name": attr.string(mandatory = True),
        "dslx_stdlib": attr.label(mandatory = True),
        "shared_library": attr.label(allow_single_file = True, mandatory = True),
    },
)

def _xls_shared_library_link_impl(ctx):
    cc_toolchain = find_cpp_toolchain(ctx)
    feature_configuration = cc_common.configure_features(
        ctx = ctx,
        cc_toolchain = cc_toolchain,
        requested_features = ctx.features,
        unsupported_features = ctx.disabled_features,
    )
    shared_library = ctx.file.shared_library
    library_to_link = cc_common.create_library_to_link(
        actions = ctx.actions,
        feature_configuration = feature_configuration,
        cc_toolchain = cc_toolchain,
        dynamic_library = shared_library,
    )
    linker_input = cc_common.create_linker_input(
        owner = ctx.label,
        libraries = depset([library_to_link]),
    )
    linking_context = cc_common.create_linking_context(
        linker_inputs = depset([linker_input]),
    )
    runtime_files = [shared_library] + ctx.files.runtime_files
    return [
        DefaultInfo(
            files = depset(runtime_files),
            runfiles = ctx.runfiles(files = runtime_files),
        ),
        CcInfo(linking_context = linking_context),
    ]

xls_shared_library_link = rule(
    implementation = _xls_shared_library_link_impl,
    attrs = {
        "runtime_files": attr.label(allow_files = True),
        "shared_library": attr.label(mandatory = True, allow_single_file = True),
        "_cc_toolchain": attr.label(default = Label("@bazel_tools//tools/cpp:current_cc_toolchain")),
    },
    fragments = ["cpp"],
    toolchains = use_cpp_toolchain(),
)
