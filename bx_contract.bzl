# SPDX-License-Identifier: Apache-2.0

"""Prove a BX child once and check the contract at each link."""

load("@bazel_skylib//lib:paths.bzl", "paths")
load(":block_ir_to_sv.bzl", "emit_block_ir_sv")
load(":bx_to_ir.bzl", "BX_LIBRARY_ATTRS", "get_bx_source_input")
load(":bx_toolchain.bzl", "prepare_bx_driver", "run_bx_driver")
load(":lean_equiv_common.bzl", "lean_source_paths")
load(":xls_toolchain.bzl", "get_selected_driver_toolchain", "require_lean_toolchain")

_VerifiedBxIrInfo = provider(
    doc = "One verified child and the exact implementation package checked by Lean.",
    fields = {
        "clock_reset": "Clock and reset convention of the proof.",
        "contract": "Resolved interface emitted after the proof succeeds.",
        "extern": "Name of the verified child.",
        "implementation": "Candidate IR File, including reachable helpers.",
    },
)

_VerifiedBxLinkInfo = provider(
    doc = "A caller linked by bx2ir after checking its resolved extern against a verified contract.",
    fields = {
        "ir_file": "The linked block IR File.",
        "top": "Caller block selected during linking.",
    },
)

_MODULE_ATTRS = dict(
    BX_LIBRARY_ATTRS,
    module_name = attr.string(doc = "Logical dotted name of the root BX module.", mandatory = True),
)

_CONTRACT_ATTRS = dict(
    _MODULE_ATTRS,
    clock_reset = attr.string(
        doc = "Clock and reset convention for the contract.",
        mandatory = True,
        values = ["sync_high_v1"],
    ),
    extern = attr.string(doc = "Name of the clocked BX extern block.", mandatory = True),
)

def _contract_args(ctx):
    return [
        "--module-name=" + ctx.attr.module_name,
        "--extern=" + ctx.attr.extern,
        "--clock-reset=" + ctx.attr.clock_reset,
    ]

def _contract_source(ctx, toolchain):
    if not ctx.attr.module_name:
        fail("module_name must be a nonempty logical BX module name", attr = "module_name")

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

def _bx_verify_ir_impl(ctx):
    toolchain = require_lean_toolchain(ctx)
    source = _contract_source(ctx, toolchain)
    command = "bx-verify-ir"
    action = prepare_bx_driver(ctx, toolchain, command, source.dslx_path, source.path_arguments, source.working_directory)

    # Bazel can present inputs as symlinks. The driver requires regular
    # files and scans both directories, so copy only the declared modules.
    copies = ctx.actions.args()
    copies.use_param_file("%s", use_always = True)
    copies.set_param_file_format("multiline")
    spec = _lean_inputs(ctx, copies, "spec", ctx.file.spec, ctx.files.spec_srcs)
    proof = _lean_inputs(ctx, copies, "proof", ctx.file.proof, ctx.files.proof_srcs)
    lean = toolchain.lean.root
    contract = ctx.outputs.contract
    ctx.actions.run_shell(
        inputs = source.inputs + action.inputs + [lean] + spec + proof,
        outputs = [contract],
        arguments = [contract.path, lean.path, copies, command] + source.arguments + _contract_args(ctx),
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
                --spec-dir="$scratch/spec" --proof-dir="$scratch/proof" > "$scratch/contract"
            mv "$scratch/contract" "$output"
        """,
        mnemonic = "BxVerifyIr",
        progress_message = "Checking the Lean contract for {} in {}".format(ctx.attr.extern, ctx.label),
    )

    return [
        _VerifiedBxIrInfo(
            contract = contract,
            implementation = source.path_arguments["--link-ir"],
            extern = ctx.attr.extern,
            clock_reset = ctx.attr.clock_reset,
        ),
        DefaultInfo(files = depset([contract])),
    ]

bx_verify_ir = rule(
    doc = "Check an implementation against an independent BX extern and trusted Lean sources.",
    implementation = _bx_verify_ir_impl,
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
    outputs = {"contract": "%{name}.contract"},
    provides = [_VerifiedBxIrInfo],
    toolchains = ["//:toolchain_type"],
)

def _bx_verified_link_impl(ctx):
    if not ctx.attr.top:
        fail("top must be a nonempty block name", attr = "top")
    toolchain = get_selected_driver_toolchain(ctx)
    source = _contract_source(ctx, toolchain)
    child = ctx.attr.verified[_VerifiedBxIrInfo]
    ir = ctx.outputs.ir_file
    paths_by_flag = dict(source.path_arguments)
    paths_by_flag["--link-ir"] = child.implementation
    paths_by_flag["--verified-contract"] = child.contract

    # The contract carries the extern and reset convention. bx2ir checks
    # both against the selected caller, with its synchronous high defaults.
    run_bx_driver(
        ctx,
        toolchain,
        command = "bx2ir",
        inputs = source.inputs + [child.implementation, child.contract],
        arguments = source.arguments + ["--top=" + ctx.attr.top, "--module-name=" + ctx.attr.module_name],
        dslx_path = source.dslx_path,
        path_arguments = paths_by_flag,
        working_directory = source.working_directory,
        output = ir,
        mnemonic = "BxVerifiedLink",
    )
    return [
        _VerifiedBxLinkInfo(ir_file = ir, top = ctx.attr.top),
        DefaultInfo(files = depset([ir])),
    ]

bx_verified_link = rule(
    doc = "Check the caller's resolved interface and link the implementation from bx_verify_ir.",
    implementation = _bx_verified_link_impl,
    attrs = dict(
        _MODULE_ATTRS,
        top = attr.string(doc = "Caller block to check and link.", mandatory = True),
        verified = attr.label(doc = "Verified child from bx_verify_ir.", providers = [_VerifiedBxIrInfo], mandatory = True),
    ),
    outputs = {"ir_file": "%{name}.block.ir"},
    provides = [_VerifiedBxLinkInfo],
    toolchains = ["//:toolchain_type"],
)

def _verified_block_ir_to_sv_impl(ctx):
    linked = ctx.attr.ir[_VerifiedBxLinkInfo]
    return emit_block_ir_sv(ctx, get_selected_driver_toolchain(ctx), linked.ir_file, linked.top)

verified_block_ir_to_sv = rule(
    doc = "Emit SystemVerilog from the exact package and top selected by bx_verified_link.",
    implementation = _verified_block_ir_to_sv_impl,
    attrs = {
        "ir": attr.label(doc = "Checked caller from bx_verified_link.", providers = [_VerifiedBxLinkInfo], mandatory = True),
        "xls_bundle": BX_LIBRARY_ATTRS["xls_bundle"],
    },
    outputs = {"sv_file": "%{name}.sv"},
    toolchains = ["//:toolchain_type"],
)
