# SPDX-License-Identifier: Apache-2.0

load(":dslx_provider.bzl", "DslxInfo")
load(":env_helpers.bzl", "python_runner_source")
load(":helpers.bzl", "get_dslx_input")
load(":xls_toolchain.bzl", "XlsArtifactBundleInfo", "declare_xls_toolchain_toml", "get_driver_artifact_inputs", "get_selected_driver_toolchain")

def _dslx_to_pipeline_eco_impl(ctx):
    dslx_input = get_dslx_input(ctx)
    srcs = list(dslx_input.srcs)

    passthrough = []

    # Delay model flag (required)
    passthrough.append("--delay_model=" + ctx.attr.delay_model)

    # Forward string-valued flags when a non-empty value is provided.
    for flag in ["input_valid_signal", "output_valid_signal", "module_name"]:
        value = getattr(ctx.attr, flag)
        if value:
            passthrough.append("--{}={}".format(flag, value))

    # Forward integer-valued timing flags when >0.
    if ctx.attr.pipeline_stages > 0:
        passthrough.append("--pipeline_stages={}".format(ctx.attr.pipeline_stages))
    if ctx.attr.clock_period_ps > 0:
        passthrough.append("--clock_period_ps={}".format(ctx.attr.clock_period_ps))

    # Validate that either pipeline_stages or clock_period_ps is specified (>0).
    if ctx.attr.pipeline_stages == 0 and ctx.attr.clock_period_ps == 0:
        fail("Please specify either 'pipeline_stages' (>0) or 'clock_period_ps' (>0)")

    # Boolean flags that are forwarded verbatim to the driver as
    #   --<flag>=true|false
    # Note that we ALWAYS forward these, even if they are at their default
    # value; this documents the chosen default in the command line.
    bool_flags = [
        "flop_inputs",
        "flop_outputs",
        "reset_data_path",
    ]
    for flag in bool_flags:
        value = getattr(ctx.attr, flag)
        passthrough.append("--{}={}".format(flag, str(value).lower()))

    # If the attribute is explicitly set ("true" or "false") forward it to
    # override whatever value may be present in the toolchain config.
    if ctx.attr.add_invariant_assertions != "":
        passthrough.append("--add_invariant_assertions={}".format(ctx.attr.add_invariant_assertions))

    # Top entry function flag
    if ctx.attr.top:
        top_entry = ctx.attr.top
    else:
        fail("Please specify the 'top' entry function to use")

    if not ctx.file.baseline_unopt_ir:
        fail("Please specify the 'baseline_unopt_ir' file to use")
    srcs.append(ctx.file.baseline_unopt_ir)

    if ctx.attr.reset:
        passthrough.append("--reset={}".format(ctx.attr.reset))

    output_sv_file = ctx.outputs.sv_file
    output_unopt_ir_file = ctx.outputs.unopt_ir_file
    output_opt_ir_file = ctx.outputs.opt_ir_file
    baseline_unopt_ir_file = ctx.file.baseline_unopt_ir
    output_baseline_verilog_file = ctx.outputs.baseline_verilog_file
    output_eco_edit_file = ctx.outputs.eco_edit_file

    runner = ctx.actions.declare_file(ctx.label.name + "_runner.py")
    ctx.actions.write(output = runner, content = python_runner_source(), is_executable = True)
    toolchain = get_selected_driver_toolchain(ctx)
    toolchain_file = declare_xls_toolchain_toml(
        ctx,
        name = "dslx_to_pipeline_eco",
        toolchain = toolchain,
        add_invariant_assertions = ctx.attr.add_invariant_assertions,
    )

    ctx.actions.run(
        inputs = srcs + [toolchain_file] + get_driver_artifact_inputs(
            toolchain,
            ["ir_converter_main", "opt_main", "codegen_main", "block_to_verilog_main"],
        ),
        executable = runner,
        outputs = [output_sv_file, output_unopt_ir_file, output_opt_ir_file, output_baseline_verilog_file, output_eco_edit_file],
        arguments = [
            "driver",
            "--driver_path",
            toolchain.driver_path,
            "--runtime_library_path",
            toolchain.runtime_library_path,
            "--toolchain",
            toolchain_file.path,
            "--stdout_path",
            output_sv_file.path,
            "dslx2pipeline-eco",
            "--ir-format=xls-compatible",
            "--dslx_input_file=" + dslx_input.root.path,
            "--dslx_top=" + top_entry,
            "--baseline_unopt_ir=" + baseline_unopt_ir_file.path,
            "--output_unopt_ir=" + output_unopt_ir_file.path,
            "--output_opt_ir=" + output_opt_ir_file.path,
            "--output_baseline_verilog_path=" + output_baseline_verilog_file.path,
            "--edits_debug_out=" + output_eco_edit_file.path,
        ] + passthrough,
        use_default_shell_env = False,
    )

    return DefaultInfo(
        files = depset(direct = [output_sv_file]),
    )

DslxToPipelineEcoAttrs = {
    "lib": attr.label(
        doc = "Library whose root module is converted. May be omitted with exactly one dependency.",
        providers = [DslxInfo],
    ),
    "deps": attr.label_list(
        doc = "Additional DSLX input libraries, or a single root library when lib is omitted.",
        providers = [DslxInfo],
    ),
    "delay_model": attr.string(
        doc = "The delay model to be used (e.g., 'asap7').",
        mandatory = True,
    ),
    "input_valid_signal": attr.string(
        doc = "The pipeline load enable signal to use for input data",
    ),
    "output_valid_signal": attr.string(
        doc = "The pipeline load enable signal for output data",
    ),
    "pipeline_stages": attr.int(
        doc = "The number of pipeline stages.",
        default = 0,
    ),
    "clock_period_ps": attr.int(
        doc = "Target clock period in picoseconds (alternative to pipeline_stages).",
        default = 0,
    ),
    "flop_inputs": attr.bool(
        doc = "Whether to flop the input ports.",
        default = True,
    ),
    "flop_outputs": attr.bool(
        doc = "Whether to flop the output ports.",
        default = True,
    ),
    "reset_data_path": attr.bool(
        doc = "Whether to generate reset logic for data-path registers.",
        default = True,
    ),
    # Tri-state: "true" / "false" / "" (unspecified). When non-empty the
    # provided value overrides the setting in the generated TOML. Using a
    # string lets us detect the unspecified case, which is not possible with
    # attr.bool.
    "add_invariant_assertions": attr.string(
        doc = "Override for invariant assertions generation: 'true', 'false', or leave empty to use toolchain default.",
        default = "",
        values = ["true", "false", ""],
    ),
    "module_name": attr.string(
        doc = "The module name to use in generation.",
        default = "",
    ),
    "reset": attr.string(
        doc = "The reset signal to use in generation.",
        default = "",
    ),
    "top": attr.string(
        doc = "The top entry function within the dependency module.",
        mandatory = True,
    ),
    "baseline_unopt_ir": attr.label(
        doc = "The unoptimized IR file of the ECO baseline.",
        mandatory = True,
        allow_single_file = [".ir"],
    ),
    "xls_bundle": attr.label(
        doc = "Optional override bundle repo label, for example @legacy_xls_toolchain//:bundle.",
        providers = [XlsArtifactBundleInfo],
    ),
}

# Keep the public rule signature stable
DslxToPipelineEcoOutputs = {
    "sv_file": "%{name}.sv",
    "unopt_ir_file": "%{name}.unopt.ir",
    "opt_ir_file": "%{name}.opt.ir",
    "baseline_verilog_file": "%{name}.baseline.sv",
    "eco_edit_file": "%{name}.edits.txt",
}

dslx_to_pipeline_eco = rule(
    doc = "Convert a DSLX file to SystemVerilog type definitions",
    implementation = _dslx_to_pipeline_eco_impl,
    attrs = DslxToPipelineEcoAttrs,
    outputs = DslxToPipelineEcoOutputs,
    toolchains = ["//:toolchain_type"],
)
