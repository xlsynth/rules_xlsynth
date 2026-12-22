# SPDX-License-Identifier: Apache-2.0

"""Compile BX into XLS block IR."""

load("@bazel_skylib//lib:paths.bzl", "paths")
load(":block_ir_provider.bzl", "BlockIrInfo")
load(":bx_provider.bzl", "BxInfo")
load(":bx_toolchain.bzl", "require_bx_toolchain", "run_bx_driver")
load(":ir_provider.bzl", "IrInfo")
load(":xls_toolchain.bzl", "XlsArtifactBundleInfo", "get_selected_driver_toolchain")

BX_SOURCE_ATTRS = {
    "lib": attr.label(
        doc = "BX library containing the root module.",
        providers = [BxInfo],
        mandatory = True,
    ),
    "link_ir": attr.label(
        doc = "Optional IR package providing BX extern declarations. An IrInfo target supplies its unoptimized package.",
        # BlockIrInfo targets may default to .sv. _link_ir_file checks plain files.
        allow_files = True,
    ),
    "reset_active_low": attr.bool(
        doc = "Use active-low reset throughout the compiled block hierarchy.",
    ),
    "warnings_as_errors": attr.bool(
        doc = "Treat BX warnings as compilation errors.",
        default = True,
    ),
    "xls_bundle": attr.label(
        doc = "Optional XLS bundle override.",
        providers = [XlsArtifactBundleInfo],
    ),
}

BX_COMPILE_ATTRS = dict(
    BX_SOURCE_ATTRS,
    reset_asynchronous = attr.bool(
        doc = "Use asynchronous reset throughout the compiled block hierarchy.",
    ),
    top = attr.string(
        doc = "Name of the BX block to select as the design top.",
        mandatory = True,
    ),
)

def _configured_import_path(path, external_repositories):
    parts = paths.normalize(path).split("/", 2)
    if len(parts) < 2 or parts[0] != "external" or parts[1] not in external_repositories:
        return path
    return paths.join("..", *parts[1:])

def _bx_stdlib_fallback(ctx, stdlib, srcs, root, roots):
    # The driver checks *all* .x paths before any .bx path. It also tries
    # foo.x for "use pkg::foo". Hide those candidates for declared BX modules
    # without modifying the shared export or hiding an unrelated nested name.
    import_dirs = {paths.normalize(path): None for path in roots}
    hidden = {}
    for src in srcs:
        if src == root or src.extension != "bx":
            continue
        directory = paths.dirname(src.short_path) or "."
        if directory in import_dirs or (paths.dirname(directory) or ".") in import_dirs:
            hidden[paths.replace_extension(src.basename, ".x")] = None
    if not hidden:
        return stdlib

    # Bazel expands the exported tree at execution time. Copy each retained
    # top-level entry once, keeping nested modules with the same name intact.
    def keep_entry(file):
        if file.is_directory:
            # aquery sees the unexpanded tree, not its individual files.
            return file.path
        if file.tree_relative_path in hidden:
            return None
        return paths.join(stdlib.path, file.tree_relative_path.split("/", 1)[0])

    fallback = ctx.actions.declare_directory(ctx.label.name + ".bx_fallback")
    entries = ctx.actions.args()
    entries.add_all([stdlib], map_each = keep_entry, uniquify = True, allow_closure = True)
    ctx.actions.run_shell(
        inputs = [stdlib],
        outputs = [fallback],
        arguments = [fallback.path, entries],
        command = """
            set -eu
            out="$1"
            shift
            mkdir -p "$out"
            # The remaining arguments are the unshadowed entries. Copy them
            # into this design's tree, following sandbox symlinks so the
            # result stands alone. Older drivers may leave no entries to copy.
            if (( $# )); then
                cp -RL -- "$@" "$out/"
            fi
        """,
        mnemonic = "BxStdlibFallback",
    )
    return fallback

def _stage_bx_sources(ctx, srcs):
    tree = ctx.actions.declare_directory(ctx.label.name + ".bx_sources")
    copies = ctx.actions.args()
    copies.use_param_file("%s", use_always = True)
    copies.set_param_file_format("multiline")
    for src in srcs:
        copies.add(src.path)
        copies.add(paths.normalize(paths.join("_main", src.short_path)))
    ctx.actions.run_shell(
        inputs = srcs,
        outputs = [tree],
        arguments = [tree.path, copies],
        command = """
            set -eu
            mkdir -p "$1/_main"
            # Sandboxes omit empty directories when all sources are external.
            : > "$1/_main/.keep"
            while IFS= read -r source && IFS= read -r destination; do
                destination="$1/$destination"
                mkdir -p "${destination%/*}"
                cp -- "$source" "$destination"
            done < "$2"
        """,
        mnemonic = "BxStageSources",
    )
    return tree

def _link_ir_file(ctx):
    target = ctx.attr.link_ir
    if BlockIrInfo in target:
        return target[BlockIrInfo].ir_file
    if IrInfo in target:
        return target[IrInfo].ir_file
    files = ctx.files.link_ir
    if len(files) != 1 or files[0].is_directory or files[0].extension != "ir":
        fail("link_ir must provide one .ir file, BlockIrInfo, or IrInfo", attr = "link_ir")
    return files[0]

def get_bx_source_input(ctx, toolchain, runfiles = False):
    """Returns the declared inputs and shared driver arguments for a BX design.

    Args:
        ctx: Rule context with BX_SOURCE_ATTRS.
        toolchain: Selected XLS driver toolchain.
        runfiles: Use paths relative to the workspace runfiles directory.

    Returns:
        A struct containing inputs, driver arguments, and the action working directory.
    """
    bx = ctx.attr.lib[BxInfo]
    srcs = bx.transitive_srcs.to_list()
    inputs = srcs
    working_directory = None
    if not runfiles:
        # Match the test runfiles layout. The driver searches its current
        # directory first, so isolate declared sources even for local builds.
        tree = _stage_bx_sources(ctx, srcs)
        inputs = [tree]
        working_directory = paths.join(tree.path, "_main")

    # Preserve explicit search-path precedence, then allow imports qualified
    # from the roots of declared source files.
    external_repositories = {src.short_path.split("/", 2)[1]: None for src in srcs if src.short_path.startswith("../")}
    roots = {_configured_import_path(path, external_repositories): None for path in toolchain.dslx_path}
    roots["."] = None
    for repository in sorted(external_repositories):
        roots["../" + repository] = None

    root_path = bx.root.short_path
    bx_stdlib = getattr(toolchain, "bx_stdlib", None)
    if bx_stdlib != None:
        # The driver would otherwise append the root's siblings *after* the
        # stdlib. Keep them ahead of this last-resort import directory.
        roots[paths.dirname(root_path) or "."] = None
        bx_stdlib = _bx_stdlib_fallback(ctx, bx_stdlib, srcs, bx.root, roots)
        inputs.append(bx_stdlib)
        if runfiles:
            roots[bx_stdlib.short_path] = None
        else:
            # Compilation runs inside the staged source tree, not the execroot.
            to_execroot = "../" * len(working_directory.split("/"))
            roots[to_execroot + bx_stdlib.path] = None

    if root_path.startswith("-"):
        root_path = "./" + root_path
    arguments = [root_path, "--warnings-as-errors=" + str(ctx.attr.warnings_as_errors).lower()]
    path_arguments = {}
    if runfiles:
        # The toolchain TOML uses an execroot path for the standard library.
        arguments.append("--dslx-stdlib-path=" + toolchain.dslx_stdlib.short_path)
    else:
        path_arguments["--dslx-stdlib-path"] = toolchain.dslx_stdlib
    if ctx.attr.reset_active_low:
        arguments.append("--reset-active-low")
    if ctx.attr.link_ir:
        link_ir = _link_ir_file(ctx)
        if runfiles:
            arguments.append("--link-ir=" + link_ir.short_path)
        else:
            path_arguments["--link-ir"] = link_ir
        inputs.append(link_ir)

    return struct(
        inputs = inputs,
        arguments = arguments,
        dslx_path = roots.keys(),
        path_arguments = path_arguments,
        working_directory = working_directory,
    )

def get_bx_compile_input(ctx, toolchain):
    """Adds design top and reset options to the shared BX source inputs.

    Args:
        ctx: Rule context with BX_COMPILE_ATTRS.
        toolchain: Selected XLS driver toolchain.

    Returns:
        A struct containing inputs, driver arguments, and the action working directory.
    """
    if not ctx.attr.top:
        fail("top must be a nonempty block name", attr = "top")
    source = get_bx_source_input(ctx, toolchain)
    arguments = source.arguments + ["--top", ctx.attr.top]
    if ctx.attr.reset_asynchronous:
        arguments.append("--reset-asynchronous")
    return struct(
        inputs = source.inputs,
        arguments = arguments,
        dslx_path = source.dslx_path,
        path_arguments = source.path_arguments,
        working_directory = source.working_directory,
    )

def _bx_to_ir_impl(ctx):
    toolchain = get_selected_driver_toolchain(ctx)
    require_bx_toolchain(toolchain, "bx2ir")
    compile_input = get_bx_compile_input(ctx, toolchain)
    ir_file = ctx.outputs.ir_file
    run_bx_driver(
        ctx,
        toolchain,
        command = "bx2ir",
        inputs = compile_input.inputs,
        arguments = compile_input.arguments,
        dslx_path = compile_input.dslx_path,
        path_arguments = compile_input.path_arguments,
        working_directory = compile_input.working_directory,
        output = ir_file,
        mnemonic = "BX2IR",
    )
    return [
        BlockIrInfo(ir_file = ir_file, top = ctx.attr.top),
        DefaultInfo(files = depset([ir_file])),
    ]

bx_to_ir = rule(
    doc = "Compile a BX design to XLS block IR.",
    implementation = _bx_to_ir_impl,
    attrs = BX_COMPILE_ATTRS,
    outputs = {"ir_file": "%{name}.block.ir"},
    provides = [BlockIrInfo],
    toolchains = ["//:toolchain_type"],
)
