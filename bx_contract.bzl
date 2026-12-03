# SPDX-License-Identifier: Apache-2.0

"""Generate a BX extern interface and check a linked child's Lean contract."""

load("@bazel_skylib//lib:paths.bzl", "paths")
load(":block_ir_provider.bzl", "BlockIrInfo")
load(":bx_to_ir.bzl", "BX_LIBRARY_ATTRS", "get_bx_source_input")
load(":bx_toolchain.bzl", "prepare_bx_driver", "run_bx_driver")
load(":lean_equiv_common.bzl", "lean_source_paths")
load(":xls_toolchain.bzl", "get_selected_driver_toolchain", "require_lean_toolchain")

_CONTRACT_ATTRS = dict(
    BX_LIBRARY_ATTRS,
    clock_reset = attr.string(
        doc = "Clock and reset convention for the contract.",
        mandatory = True,
        values = ["sync_high_v1"],
    ),
    extern = attr.string(doc = "Name of the clocked BX extern block.", mandatory = True),
)

def _contract_args(ctx):
    return ["--extern=" + ctx.attr.extern, "--clock-reset=" + ctx.attr.clock_reset]

def _contract_source(ctx, toolchain):
    # An import outside the staged source tree could change without
    # invalidating the proof. Use external/<repo> for declared external files.
    for path in toolchain.dslx_path:
        if paths.is_absolute(path) or paths.normalize(path).split("/")[0] == "..":
            fail("BX contract imports must stay inside the declared source tree: " + path)
    return get_bx_source_input(ctx, toolchain)

def _bx_extern_to_lean_impl(ctx):
    toolchain = get_selected_driver_toolchain(ctx)
    source = _contract_source(ctx, toolchain)
    run_bx_driver(
        ctx,
        toolchain,
        command = "bx-extern-to-lean",
        inputs = source.inputs,
        arguments = source.arguments + _contract_args(ctx),
        dslx_path = source.dslx_path,
        path_arguments = source.path_arguments,
        working_directory = source.working_directory,
        output = ctx.outputs.interface,
        mnemonic = "BxExternToLean",
    )
    return DefaultInfo(files = depset([ctx.outputs.interface]))

bx_extern_to_lean = rule(
    doc = "Generate Interface.lean from an extern declaration without an implementation.",
    implementation = _bx_extern_to_lean_impl,
    attrs = _CONTRACT_ATTRS,
    outputs = {"interface": "%{name}/Interface.lean"},
    toolchains = ["//:toolchain_type"],
)

def _lean_inputs(ctx, copies, directory, entry, srcs):
    expected = directory.capitalize() + ".lean"
    if entry.basename != expected:
        fail("expected " + expected, attr = directory)
    files = lean_source_paths(ctx, entry, srcs)
    for path, file in files.items():
        copies.add(file.path)
        copies.add(directory + "/" + path)
    return files.values()

def _bx_verify_link_impl(ctx):
    toolchain = require_lean_toolchain(ctx)
    source = _contract_source(ctx, toolchain)
    command = "bx-verify-link"
    action = prepare_bx_driver(ctx, toolchain, command, source.dslx_path, source.path_arguments, source.working_directory)

    # Bazel can present inputs as symlinks. The driver requires regular
    # files and scans both directories, so copy only the declared modules.
    copies = ctx.actions.args()
    copies.use_param_file("%s", use_always = True)
    copies.set_param_file_format("multiline")
    spec = _lean_inputs(ctx, copies, "spec", ctx.file.spec, ctx.files.spec_srcs)
    proof = _lean_inputs(ctx, copies, "proof", ctx.file.proof, ctx.files.proof_srcs)
    lean = toolchain.lean.root
    ir = ctx.outputs.ir_file
    ctx.actions.run_shell(
        inputs = source.inputs + action.inputs + [lean] + spec + proof,
        outputs = [ir],
        arguments = [ir.path, lean.path, copies, command] + source.arguments + _contract_args(ctx),
        command = action.setup + """
            output="$execroot/$1"
            bin="$execroot/$2/bin"
            manifest="$execroot/$3"
            shift 3
            scratch=$(mktemp -d "$output.tmp.XXXXXXXX")
            trap 'rm -rf "$scratch"' EXIT
            while IFS= read -r source && IFS= read -r relative; do
                dest="$scratch/$relative"
                mkdir -p "${dest%/*}"
                cp "$execroot/$source" "$dest"
            done < "$manifest"
            export PATH="$bin:/usr/bin:/bin"
            """ + action.driver + """ \\
                --lean="$bin/lean" --work-dir="$scratch/work" \\
                --spec-dir="$scratch/spec" --proof-dir="$scratch/proof" > "$scratch/linked.ir"
            mv "$scratch/linked.ir" "$output"
        """,
        mnemonic = "BxVerifyLink",
        progress_message = "Checking the Lean contract for {} in {}".format(ctx.attr.extern, ctx.label),
    )

    # Keep the top selected by the driver in the exact package it checked.
    return [
        BlockIrInfo(ir_file = ir, top = ""),
        DefaultInfo(files = depset([ir])),
    ]

bx_verify_link = rule(
    doc = "Emit linked block IR only after checking a direct child's contract. Use trusted Lean sources.",
    implementation = _bx_verify_link_impl,
    attrs = dict(
        _CONTRACT_ATTRS,
        link_ir = attr.label(
            doc = "Implementation package. Accepts BlockIrInfo, unoptimized IrInfo or one .ir file.",
            allow_files = [".ir"],
            mandatory = True,
        ),
        spec = attr.label(doc = "Spec.lean defining Spec.Holds.", allow_single_file = [".lean"], mandatory = True),
        spec_srcs = attr.label_list(doc = "Additional modules under the specification directory.", allow_files = [".lean"]),
        proof = attr.label(doc = "Proof.lean proving Proof.satisfies.", allow_single_file = [".lean"], mandatory = True),
        proof_srcs = attr.label_list(doc = "Additional modules under the proof directory.", allow_files = [".lean"]),
    ),
    outputs = {"ir_file": "%{name}.block.ir"},
    provides = [BlockIrInfo],
    toolchains = ["//:toolchain_type"],
)
