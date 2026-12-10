# `rules_xlsynth`

[![CI](https://github.com/xlsynth/rules_xlsynth/actions/workflows/ci.yml/badge.svg)](https://github.com/xlsynth/rules_xlsynth/actions/workflows/ci.yml)

### Workspace toolchains

`rules_xlsynth` now selects XLS artifacts from `MODULE.bazel` through the `xls`
module extension. A workspace instantiates one or more named bundles with
`xls.toolchain(...)`, exposes the derived runtime and toolchain repos with
`use_repo(...)`, and registers one default toolchain repo with
`register_toolchains("@<name>_toolchain//:all")`.

```starlark
bazel_dep(name = "rules_xlsynth", version = "<release>")

xls = use_extension("@rules_xlsynth//:extensions.bzl", "xls")

xls.toolchain(
    name = "workspace_xls",
    xls_version = "0.62.0",
    xlsynth_driver_version = "0.83.0",
    artifact_source = "auto",
    installed_tools_root_prefix = "/opt/xlsynth",
    installed_driver_root_prefix = "/opt/xlsynth-driver",
)

xls.toolchain(
    name = "legacy_xls",
    xls_version = "0.37.0",
    xlsynth_driver_version = "0.32.0",
    artifact_source = "download_only",
)

use_repo(
    xls,
    "workspace_xls_runtime",
    "workspace_xls_toolchain",
    "legacy_xls_runtime",
    "legacy_xls_toolchain",
)
register_toolchains("@workspace_xls_toolchain//:all")
```

`artifact_source` chooses how each bundle repo is materialized:

- `auto` probes the consumer-owned installed layout and otherwise downloads the
  release artifacts.
- `installed_only` requires the matching installed layout.
- `download_only` always downloads the release artifacts.
- `local_paths` uses explicit paths supplied by the consumer workspace.

For the installed-layout modes, `rules_xlsynth` derives exact-version paths as:

- `<installed_tools_root_prefix>/v<xls_version>` for the tools tree
- `<installed_tools_root_prefix>/v<xls_version>/xls/dslx/stdlib` for the DSLX
  stdlib
- `<installed_tools_root_prefix>/v<xls_version>/libxls.{so,dylib}` for `libxls`
- `<installed_driver_root_prefix>/<xlsynth_driver_version>/bin/xlsynth-driver`
  for the driver binary

The attributes accepted by each mode are strict, but runtime and driver inputs
are resolved at different times:

- The runtime repo for `local_paths` requires `local_tools_path`,
  `local_dslx_stdlib_path`, and `local_libxls_path`. `local_driver_path` is
  required only when a driver-backed bundle/action is built.
- The runtime repo for `auto` and `installed_only` requires an XLS release pin
  through `xls_version` and `installed_tools_root_prefix`.
  `xlsynth_driver_version` and `installed_driver_root_prefix` are required only
  when a driver-backed bundle/action is built.
- `download_only` requires exactly one XLS release or Git pin through
  `xls_version` or `xls_git_revision`. A driver-backed bundle similarly requires
  exactly one `xlsynth_driver_version` or `xlsynth_driver_git_revision`.
- `local_paths` does not accept `xls_version` or `xlsynth_driver_version`;
  the other modes accept no local artifact overrides.
- `download_only` does not accept any `installed_*` attrs.

For provenance-sensitive consumers, `emit_resolved_identity = True` makes the
module extension emit `resolved_identity.json` in its generated runtime
repository. Public `xls_runtime_surface` targets remain non-identity surfaces.
The generated toolchain passes the same-repository manifest to the lazy driver
action, which validates it against the exact selected `xlsynth-crate` pin and
emits the sidecar exposed by the bundle provider. The manifest cannot be
attached to consumer-owned runtime inputs through the public runtime rule:
identity-bearing drivers are accepted only at the generated root targets in the
canonical paired `*_runtime` and `*_toolchain` repositories. Hand-written
identity-bearing driver targets fail analysis.
That manifest records typed `xlsynth-crate` and XLS pins, the exact resolved
source revisions, the published XLS release selected for artifacts, and the XLS
release implied by `xlsynth-sys/build.rs`. The two release namespaces are
independent: for example, an `xlsynth-crate` release may select a differently
numbered XLS release. Identity-capable bundles validate the implied and explicit
XLS releases by default; `allow_xls_pin_mismatch = True` is an explicit
development override. Trusted identity emission requires
`artifact_source = "download_only"` so the bundle cannot silently reuse
consumer-owned installed or local artifacts.

Identity-capable bundles may use `xlsynth_driver_git_revision = "<40-char SHA>"`
instead of `xlsynth_driver_version`; the lazy driver action then installs with
Cargo `--git ... --rev <SHA>`. Reusing an installed Git-pinned driver requires
an adjacent `xlsynth-driver.provenance.json` that binds the canonical source
repository, exact revision, and driver digest. `auto` reinstalls when that
proof is absent or stale; `installed_only` reports an error. They may use
`xls_git_revision = "<40-char SHA>"` instead of `xls_version` only when that
exact XLS SHA maps to one published `xlsynth/xlsynth` release tag. `local_paths`
bundles remain available for local development but cannot emit trusted resolved
identity.

This is a Bazel graph-integrity boundary, not a cryptographic attestation
against a consumer that replaces `rules_xlsynth`, overrides an
extension-generated repository, or otherwise controls the trusted module graph.
Provenance-sensitive consumers must pin and control the `rules_xlsynth` source
and generated module configuration, as Auto-SPO does.

Registering or loading `@<name>_toolchain` is metadata-only: it defines the
toolchain, bundle, and `xlsynth-driver` targets, but does not copy, execute,
download, or compile the driver. Driver materialization is a declared Bazel
action behind `@<name>_toolchain//:xlsynth-driver` and behind rule actions that
consume the driver from `@<name>_toolchain//:bundle`.

When `auto` falls back to a download or `download_only` is selected, a
driver-backed action builds `xlsynth-driver` with
`rustup run nightly cargo install`. The build host needs `rustup`, `protoc`,
and the system Bitwuzla libraries. If the nightly toolchain is missing,
`rules_xlsynth` bootstraps a repo-local `rustup` home before installing the driver.

[CI](.github/workflows/ci.yml) builds the default driver and an older release
in parallel on floating Rust nightly. Each source build logs the compiler revision
and sccache statistics. The full presubmit uses the release pair in
[xlsynth-versions.toml](xlsynth-versions.toml). The older release runs the same
function/proc conversion tests and a DSLX-to-pipeline smoke test. Run them locally
with Bazel:

```sh
bazel test -c opt --extra_toolchains=@compat_xls_toolchain//:toolchain \
  --@rules_xlsynth//config:dslx_path=dslx_to_ir_tests/import_root_a:dslx_to_ir_tests/import_root_b \
  //compatibility:older_release_pipeline_test //dslx_to_ir_tests:conversion_tests
```

Each `xls.toolchain(...)` call now exports two public repos:

- `@<name>_runtime` for runtime files, `xlsynth-sys` wiring, tools, and `libxls`
- `@<name>_toolchain` for `:bundle`, `:toolchain`, `:xlsynth-driver`, and
  the `@<name>_toolchain//:all` registration pattern

When a local or installed driver path is configured, the module extension
creates a private generated repo that exposes that host driver file as a
declared input to `@<name>_toolchain//:xlsynth-driver`. Downstream workspaces
do not use that repo directly or publish it with `use_repo(...)`.

The runtime repo exposes:

- `@<name>_runtime//:libxls` and `@<name>_runtime//:libxls_link` for native consumers
- `@<name>_runtime//:dslx_stdlib` for packages that need the standard library tree
- `@<name>_runtime//:xlsynth_sys_artifact_config` for the modern single-file
  `xlsynth-sys` build-script contract
- `@<name>_runtime//:xlsynth_sys_legacy_stdlib` and
  `@<name>_runtime//:xlsynth_sys_legacy_dso` for frozen `xlsynth-sys` releases that
  still use the paired `DSLX_STDLIB_PATH` / `XLS_DSO_PATH` contract
- `@<name>_runtime//:xlsynth_sys_dep` for the preferred `xlsynth-sys`
  runtime-plus-link contract
- `@<name>_runtime//:xlsynth_sys_runtime_files` and `@<name>_runtime//:xlsynth_sys_link_dep`
  as compatibility exports for callers that still spell runtime and link
  separately
- `@<name>_runtime//:libxls_runtime_files`, which now means the closed native
  runtime file set for the selected `libxls`

`xlsynth-sys` consumers should prefer `xlsynth_sys_artifact_config`,
`xlsynth_sys_dep`, and, for frozen releases, `xlsynth_sys_legacy_stdlib` plus
`xlsynth_sys_legacy_dso`, rather than spelling generic bundle internals like
`artifact_config`, `libxls_file`, `libxls`, or `dslx_stdlib` directly in
downstream `MODULE.bazel` files.

Supported DSLX rules may opt out of the registered default bundle with
`xls_bundle = "@<name>_toolchain//:bundle"`. Today that escape hatch is available on
`dslx_library`, `dslx_test`, `dslx_to_ir`, `dslx_prove_quickcheck_test`,
`dslx_to_sv_types`, `dslx_to_pipeline`, `dslx_to_pipeline_eco`, and
`dslx_stitch_pipeline`.

```starlark
dslx_to_pipeline(
    name = "legacy_pipeline",
    delay_model = "asap7",
    pipeline_stages = 1,
    top = "main",
    deps = [":my_dslx_library"],
    xls_bundle = "@legacy_xls_toolchain//:bundle",
)
```

Each `dslx_library` also exposes the producer pins selected by that specific
library. The public `DslxSelectedToolchainInfo` provider, exported by
`@rules_xlsynth//:rules.bzl`, contains `xls_pin`, `xlsynth_crate_pin`, and the
opt-in `metadata` output. A pipeline override does not change the toolchain
selected by its dependency. To select the legacy producer pins for a library,
apply the override to that library itself:

```starlark
dslx_library(
    name = "my_legacy_dslx_library",
    srcs = ["my_dslx_library.x"],
    xls_bundle = "@legacy_xls_toolchain//:bundle",
)
```

The overridden library reports XLS `v0.37.0` and XLSynth `v0.32.0`; a library
without its own override continues to report the registered default.

In Starlark, each available producer pin is a struct accessed through
`provider.xls_pin.kind` and `provider.xls_pin.value` or the corresponding
`provider.xlsynth_crate_pin` fields.

Request the machine-readable output without building the library's normal
typecheck output:

```shell
bazel build --output_groups=selected_toolchain //path:my_dslx_library
bazel build --output_groups=selected_toolchain //path:my_legacy_dslx_library
```

The generated `<target>.selected_toolchain.json` contains separately versioned
producer pins:

```json
{
  "schema_version": 1,
  "xls_pin": {"kind": "release_tag", "value": "v0.62.0"},
  "xlsynth_crate_pin": {"kind": "release_tag", "value": "v0.83.0"}
}
```

Git-pinned producers use `"kind": "git_revision"` with a lowercase,
40-character revision. Each producer is independently `null` when its identity
is unavailable, including versionless local bundles and older externally
defined toolchains. This output describes declared configuration and does not
authenticate executable contents. Trusted `resolved_identity.json` authenticates only
downloaded artifacts; neither metadata mechanism authenticates installed or
local executables.

Artifact-path build settings such as
`--@rules_xlsynth//config:driver_path=...`,
`--@rules_xlsynth//config:tools_path=...`,
`--@rules_xlsynth//config:runtime_library_path=...`, and
`--@rules_xlsynth//config:dslx_stdlib_path=...` are no longer supported.
Artifact selection lives only in `MODULE.bazel`. The remaining
`@rules_xlsynth//config:*` settings are behavior knobs, such as extra DSLX
search paths or warning toggles.

Self-hosted examples in this repo:

- `examples/workspace_toolchain_smoke/` shows one registered default bundle and
  one explicit `xls_bundle` override without any `.bazelrc` artifact flags.
- `examples/workspace_toolchain_local_dev/` shows a `local_paths` workspace
  rooted at `/tmp/xls-local-dev/`.

### `dslx_library`, `dslx_test` - libraries/tests for DSLX files

```starlark
load("@rules_xlsynth//:rules.bzl", "dslx_library", "dslx_test")

dslx_library(
    name = "my_dslx_library",
    srcs = ["my_dslx_library.x"],
)

# `dslx_test` can run all the inline tests in an associated library.
dslx_test(
    name = "my_dslx_library_test",
    deps = [":my_dslx_library"],
)
```

Libraries containing multiple source files must name their root module explicitly:

```starlark
dslx_library(
    name = "adder",
    root = "adder.x",
    srcs = ["adder.x", "optimized.x"],
)

dslx_test(
    name = "adder_test",
    lib = ":adder",
)
```

`root` must be one of the library's direct `srcs`. A single-source library may
omit it. Neither `srcs` nor `deps` ordering selects a module: all typechecking,
tests, proofs, and conversions use the declared root, with the other sources
available for imports. This does not separately typecheck unused source files.
`dslx_test(src = ..., deps = ...)` still selects the explicit test source.

`dslx_to_pipeline`, `dslx_to_pipeline_eco`, and `dslx_to_sv_types` accept `lib`
to select the root library and `deps` for additional inputs. Their existing
`deps = [":one_library"]` shorthand remains valid. Multiple dependencies without
`lib` are ambiguous and fail analysis.

Migration: multi-source libraries that previously relied on the last source
must add `root`; conversion rules that relied on the last dependency must add
`lib`. Custom rules using `DslxInfo` must use its `root` File and
`transitive_srcs` depset, which includes the root. The old `dag` field and DAG
construction functions have been removed. The source depset has no meaningful
ordering, and consumers must not infer a root from it.

Use `disable_warnings` to suppress warnings for one interpreter test:

```starlark
dslx_test(
    name = "my_dslx_library_unused_definition_test",
    lib = ":my_dslx_library",
    disable_warnings = ["unused_definition"],
)
```

This list adds to the suppressions configured with
`--@rules_xlsynth//config:disable_warnings=...`. It defaults to `[]` and affects
only this test invocation; building the library separately or running other
targets still uses their configured warning behavior.

### `dslx_fmt_test` - format DSLX files

```starlark
load("@rules_xlsynth//:rules.bzl", "dslx_fmt_test")

dslx_fmt_test(
    name = "dslx_fmt_test",
    srcs = glob(["*.x"]),
)
```

### `dslx_to_sv_types` - create `_pkg.sv` file

```starlark
load("@rules_xlsynth//:rules.bzl", "dslx_to_sv_types")

dslx_to_sv_types(
    name = "my_dslx_library_pkg",
    deps = [":my_dslx_library"],
    sv_enum_case_naming_policy = "unqualified",
    sv_struct_field_ordering = "as_declared",
)
```

`sv_enum_case_naming_policy` is required. Allowed values (matching
`xlsynth-driver`) are `unqualified` and `enum_qualified`.

`sv_struct_field_ordering` is optional. Allowed values are `as_declared`
(default) and `reversed`.

The selected bundle records whether its `xlsynth-driver` supports the
`--sv_enum_case_naming_policy` CLI flag. Older bundles still work with
`sv_enum_case_naming_policy = "unqualified"`; `enum_qualified` only works when
the chosen workspace bundle or explicit `xls_bundle` advertises support.

Older bundles also keep working with the default
`sv_struct_field_ordering = "as_declared"` behavior. The explicit `reversed`
mode only works when the chosen workspace bundle or explicit `xls_bundle`
advertises support for `--sv_struct_field_ordering`.

### `dslx_to_ir` - convert a DSLX function or proc to IR

Given a DSLX library in `lib`, this rule converts the function or proc named by
`top` in that library's root module. It generates two XLS IR packages:

- `<name>.ir`: the converter's unoptimized package, including any elaborated
  proc network.
- `<name>.opt.ir`: that package after XLS optimization. Optimization can inline
  spawned procs and change the package's internal structure.

```starlark
load("@rules_xlsynth//:rules.bzl", "dslx_to_ir")

dslx_to_ir(
    name = "my_dslx_library_ir",
    lib = ":my_dslx_library",
    top = "main",
)
```

Use the same rule for a proc, setting `top` to its DSLX name. The converter marks
the IR entrypoint, and optimization uses that marker; callers do not need to
know generated IR symbol names. `IrInfo.ir_file` and `IrInfo.opt_ir_file` expose
the two packages to other rules. Existing function callers retain the same
attributes, output filenames, and provider fields. Generated IR text is not a
stable byte-for-byte interface.

Conversion uses native `ir_converter_main` and `opt_main` from its selected
bundle, with the configured stdlib, import roots, and warning settings. It does
not require the bundle's driver to be built. The conversion target selects its
own registered toolchain or explicit `xls_bundle`; it does not inherit the
bundle override of its `dslx_library` dependency.

Producing proc IR does not add proc support to function-only consumers such as
`ir_to_gates`, `ir_prove_equiv_test`, or `ir_fn_lean_equiv_test`. Check the
consumer's input contract before passing a proc package. This rule produces IR;
it does not simulate proc execution or schedule a proc network into RTL.

### BX libraries, Block IR, and SystemVerilog

BX describes RTL with explicit registers, enables, feedback, and block
instances. For these rules, select a bundle with `xlsynth_driver_version =
"0.83.0"` and `xls_version = "0.62.0"`. Use the registered bundle or set
`xls_bundle` on a target. The `bx_to_sv` macro uses the same
bundle for both steps.

```starlark
load("@rules_xlsynth//:rules.bzl", "block_ir_to_sv", "bx_library", "bx_to_ir", "bx_to_sv", "dslx_library")

bx_library(
    name = "counter_cells",
    srcs = ["counter_cells.bx"],
)

dslx_library(
    name = "counter_math",
    srcs = ["counter_math.x"],
)

bx_library(
    name = "counter_bx",
    srcs = ["counter.bx"],
    deps = [":counter_cells"],
    dslx_deps = [":counter_math"],
)

bx_to_sv(
    name = "counter_rtl",
    lib = ":counter_bx",
    top = "counter",
)

bx_to_ir(
    name = "counter_ir",
    lib = ":counter_bx",
    top = "counter",
)

block_ir_to_sv(
    name = "counter_named_rtl",
    ir = ":counter_ir",
    lower_ir = True,
    module_name = "my_counter",
)
```

Set `root` to one of the direct `srcs` for a multi-source `bx_library`.
Libraries carry the root and transitive sources in `BxInfo`. They may contain
generic blocks, functions, or types, and the driver checks imported
declarations during design compilation. The rules pass explicit toolchain
import paths followed by the roots of the declared source files. Builds stage
the declared sources in the same layout used by test runfiles. An explicit
`external/<repository>` path into a declared external repository resolves to
`../<repository>` in that layout. Use paths qualified from a repository root
for imports across packages.

`bx_to_ir` produces `<name>.block.ir` and exports `BlockIrInfo` with the
selected top. Set `link_ir` to one IR package providing the implementations
for BX `extern fn` and `extern block` declarations. A `dslx_to_ir` target
supplies its unoptimized package. `reset_active_low` and
`reset_asynchronous` default to `False` and apply to the hierarchy.
`warnings_as_errors` defaults to `True`. `bx_to_sv` also accepts these
attributes.

`block_ir_to_sv` emits `<name>.sv` with the top module and its instantiated
modules using the driver's default RTL layout, which supports register
feedback. It accepts a single package-form `.ir` file. Supply `top` if the
package has no marked top block. Set `lower_ir = True` to inline function calls
and maps and unroll counted loops before emission. `bx_to_sv` enables this
lowering by default.

### Verify a BX child once and check each caller

The [delay example](testdata/bx_contract/BUILD.bazel) has two callers and one
proof. After reset, `delay` returns zero, then the previous cycle's two-bit
operation code. Its owner can write the specification before either caller
or the implementation exists.

| Target | What Bazel checks or builds |
| --- | --- |
| `:interface` | Generate `interface/Interface.lean` from the owner's BX extern and its imports. |
| `:verified_delay` | Run Lean on the child IR, its reachable helpers and the owner's contract. Success produces a resolved interface for the linker. |
| `:checked`, `:second_checked` | Run `bx2ir` separately for each caller. Check the caller's resolved interface and link the exact IR package supplied to the proof. |
| `:rtl`, `:second_rtl` | Emit SystemVerilog from each checked package and its selected top. |

For example, the owner declares `FREE = 2` and `DEQUEUE = 3`. If a caller
imports the opposite codes, the pins still have the right widths for ordinary
linking. The verified link rejects that caller. A caller-only edit that keeps
the same interface reruns the link and reuses the child proof.

Use separate `bx_library` targets for the declaration and each caller.
Declare all BX and DSLX imports in the corresponding libraries. Set
`module_name` to each root's logical dotted module name so a change in
the build directory cannot rename a type. The rules reject absolute import
roots and paths above the workspace. Use `external/<repository>` for a
declared external dependency.

```starlark
load("@rules_xlsynth//:rules.bzl", "bx_extern_to_lean", "bx_verified_link", "bx_verify_ir", "verified_block_ir_to_sv")

CHILD = "delay"
CONTRACT_MODULE = "testdata.bx_contract.contract"

bx_extern_to_lean(
    name = "interface",
    lib = ":declaration",
    module_name = CONTRACT_MODULE,
    extern = CHILD,
)

bx_verify_ir(
    name = "verified_delay",
    lib = ":declaration",
    module_name = CONTRACT_MODULE,
    extern = CHILD,
    link_ir = "delay.ir",
    spec = "spec/Spec.lean",
    spec_srcs = ["spec/Delay/Expected.lean"],
    proof = "proof/Proof.lean",
    proof_srcs = ["proof/Delay/Correct.lean"],
)

bx_verified_link(
    name = "checked",
    lib = ":caller",
    module_name = "testdata.bx_contract.caller",
    top = "caller",
    verified = ":verified_delay",
)

verified_block_ir_to_sv(name = "rtl", ir = ":checked")
```

`bx_verify_ir` reads the child's reset from `link_ir` and requires it to be
synchronous and active high. Under the `sync_high_v1` proof convention,
the child starts with arbitrary register values and
takes one synchronous reset edge with reset high and arbitrary inputs.
The contract observes subsequent cycles with reset held low. Define
`Spec.Holds` on the public pins and prove
`Proof.satisfies : Target.Satisfies`. List all local Lean imports in
`spec_srcs` or `proof_srcs`, including indirect imports. Place each helper
under the directory of its entry file (`Spec.lean` or `Proof.lean`), following
its Lean module path.

The proof action depends on the declaration and its imports, the entire
`link_ir` package, the specification and proof sources, tools and options.
Supply `link_ir` as for `bx_to_ir`. Reuse the same `bx_verify_ir` target in
each verified link. The link gets the implementation from that target.
`verified_block_ir_to_sv` accepts only a `bx_verified_link` target and has
no top override. For ordinary linking without a proof, use `bx_to_ir` and
`block_ir_to_sv`.

Trust the Lean sources, tools and cache writers. The proof covers the child
and relies on the linker preserving its behavior. Check the parent's wiring,
any assumptions on its inputs and the translation to RTL separately. Consume
outputs only after a successful build.

To run the [integration test](scripts/bx_contract/check.py) on Linux x86-64,
run `python3 scripts/bx_contract/check.py -v` from the repository root with
the [CI build prerequisites](.github/workflows/ci.yml). The
[test toolchain](scripts/bx_contract/MODULE.bazel) builds the pinned driver
and supplies XLS 0.65.2 and Lean 4.34.1 through the normal Bazel extension.
The default 0.83.0 driver lacks the contract commands. For local testing,
set `RULES_XLSYNTH_TEST_DRIVER` to the executable,
`RULES_XLSYNTH_TEST_XLS_ROOT` to the directory containing the XLS tools,
`libxls.so` and `xls/dslx/stdlib`, and `RULES_XLSYNTH_TEST_LEAN_ROOT` to the
Lean installation containing `bin/lean`. The local driver must link against
`libxls.so`. The test creates a temporary workspace and a fresh action cache.
It checks proof reuse, disk cache restoration and rejection of changed
implementations, helpers, specifications, proofs and caller encodings.

### `bx_to_gv` - map BX to a gate-level netlist

`bx_to_gv` accepts the same compilation attributes as `bx_to_ir` and
produces `<name>.gv` using the driver's native mapper. The required
`liberty_proto` input is a normalized Liberty library with the cells the
design needs. The mapper supports register enables and synchronous resets.
Use `bx_to_sv` to emit RTL with asynchronous resets.

```starlark
load("@rules_xlsynth//:rules.bzl", "bx_to_gv")

bx_to_gv(
    name = "counter_mapped",
    lib = ":counter_bx",
    top = "counter",
    liberty_proto = "cells.textproto",
)
```

### Run and prove BX properties

`bx_test` runs `#[test]` functions and blocks and samples clocked
`#[quickcheck]` and `#[invariant]` blocks. Set `quickcheck_trials`,
`invariant_cycles`, and `seed` to control and reproduce sampling. Pass
`seed` as a decimal string to cover the full unsigned 64-bit range. Set
`cross_check_vastly = True` to compare samples against generated RTL.

`bx_prove_quickcheck_test` proves each clocked QuickCheck over its declared
tick schedule, for all legal stimulus and initial DUT state.
`bx_prove_invariant_test` checks invariants and their lemmas with k-induction
from the declared initialization. Set `max_depth` to cap the induction
depth or set `mode = "bmc"` to check a prefix of that many cycles. Both
proof rules support `time_limit_ms` per solver query and require a
Bitwuzla-enabled driver. Disproved and inconclusive properties fail the
Bazel test, with diagnostics in the test log.

These rules run declarations in the root file of `lib`. Imports supply
dependencies. All three accept `link_ir`, `warnings_as_errors`,
`reset_active_low`, and `xls_bundle`, and use synchronous reset.

```starlark
load("@rules_xlsynth//:rules.bzl", "bx_prove_invariant_test", "bx_prove_quickcheck_test", "bx_test")

bx_test(
    name = "counter_bx_test",
    lib = ":counter_bx",
    quickcheck_trials = 200,
    seed = "42",
)

bx_prove_quickcheck_test(
    name = "counter_quickcheck_proof_test",
    lib = ":counter_bx",
    time_limit_ms = 30000,
)

bx_prove_invariant_test(
    name = "counter_invariant_proof_test",
    lib = ":counter_bx",
    max_depth = 8,
)
```

Run `bazel test //sample_bx/...` to build and verify the hierarchical BX
accumulator and mapped inverter. The accumulator QuickCheck exercises reset,
update, and hold with the Vastly RTL cross-check enabled.

### `ir_to_delay_info` - convert IR to delay info

```starlark
load("@rules_xlsynth//:rules.bzl", "ir_to_delay_info")

ir_to_delay_info(
    name = "my_dslx_library_delay_info",
    ir = ":my_dslx_library_ir",
    delay_model = "asap7",
    top = "main",
)
```

### `dslx_prove_quickcheck_test` - prove quickcheck holds for entire input domain

Runs `xlsynth-driver prove-quickcheck --solver bitwuzla` using the selected
toolchain or explicit `xls_bundle`. The driver must include Bitwuzla support;
download-backed bundles build it with `with-bitwuzla-system`. Cargo builds need
the system Bitwuzla development libraries, and dynamically linked drivers need
the matching libraries at runtime. Existing Bitwuzla-enabled installed drivers
are reused. There is no fallback to the native XLS/Z3 prover.

`top` is a full-match regular expression over QuickCheck function names. Omit
it to prove every QuickCheck in the library; selecting no properties fails.
Assertions must never fail (`--assertion-semantics never`). Bazel supplies its
default target-level test result; property diagnostics remain in the test log.
Under `bazel test`, the driver's JSON report is saved as the undeclared test
output `quickcheck.json`. The rule first runs the selected XLS typechecker to
enforce configured warning settings.
The rule adds no separate XLS IR optimization step; optimization follows the
selected driver's behavior (older releases use unoptimized IR). Proof runtimes
may differ from native XLS proving.

```starlark
load("@rules_xlsynth//:rules.bzl", "dslx_prove_quickcheck_test")

# Tests that we can prove the quickcheck holds for its entire input domain.
dslx_prove_quickcheck_test(
    name = "quickcheck_various_things_proof_test",
    lib = ":my_dslx_library",
    top = "quickcheck_various_things",
)
```

### `ir_prove_equiv_test` - prove two IR functions equivalent

Runs the selected driver's `ir-equiv` command for the `lhs`, `rhs`, and `top`
attributes. Under `bazel test`, it saves the driver's JSON report as the
undeclared test output `ir_equiv.json`, including `success` and `error_str`.
The report is available for both successful proofs and counterexamples; a
failure result alone is not evidence of non-equivalence because solver errors
and inconclusive results also fail.

### Lean equivalence tests for DSLX and XLS IR functions

Use `dslx_lean_equiv_test` to prove two DSLX functions return equal results for
every input. Supply a `dslx_library` and a top function name on each side. The
rule lowers and optimizes both functions with the registered XLS toolchain.

```starlark
load("@rules_xlsynth//:rules.bzl", "dslx_lean_equiv_test")

dslx_lean_equiv_test(
    name = "dslx_identity_test",
    lhs = ":identity_lib",
    lhs_top = "identity",
    rhs = ":reference_lib",
    rhs_top = "add_zero",
    proof = "Reflexivity.lean",
    proof_theorem = "Reflexivity.equivalent",
)
```

Use `ir_fn_lean_equiv_test` to start at the IR boundary. Its `lhs` and `rhs`
each accept a single `.ir` file or a `dslx_to_ir` target providing optimized
IR. The driver selects the package top or sole function on each side.
Set `lhs_top` or `rhs_top` to select another IR function. The argument and
result types must match.

Both rules accept optional `lhs_ir_sha256` and `rhs_ir_sha256` attributes.
Each pins the exact bytes of the entire IR package passed to Lean preparation,
including comments and source-position metadata. For a DSLX library or an
`IrInfo` target this is the optimized `.opt.ir` output. For a supplied `.ir`
file it is that file as written. Set either or both to a 64-digit SHA-256 hex
digest. A mismatch stops preparation and prints the expected and actual
digests. The proof report records the verified sides in `ir_sha256`.

Both rules generate the proposition `Target.Equivalent` from the selected
functions. Supply an ordinary Lean module that imports `Target`, and name
the theorem that proves the proposition. For the example above, the
optimizer reduces both functions to the identity, so the proof is:

```lean
import Target

theorem Reflexivity.equivalent : Target.Equivalent := by
  intro x
  rfl
```

List any additional local modules in `proof_srcs`. Their paths under the proof
file's directory determine their module names. The driver checks the compiled
proof against the generated proposition and audits its dependencies. The
default `allow_native_checks = True` permits replaying closed Boolean checks
using native evaluation. Set it to `False` to require a kernel-only proof
using at most Lean’s three standard axioms (`propext`, `Classical.choice` and
`Quot.sound`). In this mode the test also requires the verifier to report zero
native checks.

Configure the proof toolchain in `MODULE.bazel`. For example:

```starlark
xls.toolchain(
    name = "proof_xls",
    artifact_source = "download_only",
    xls_version = "0.62.0",
    xlsynth_driver_version = "0.83.0",
    lean_artifact_source = "download_only",
    lean_version = "4.34.1",
)
use_repo(xls, "proof_xls_toolchain")
```

This example downloads prebuilt XLS tools and Lean, and builds `xlsynth-driver`
from source with the `with-bitwuzla-system` feature. Put `rustup` and `protoc`
on the build host's `PATH`. On Ubuntu, the linker needs `libbitwuzla.so` when
building the driver, and the dynamic loader needs the matching shared libraries
when the driver runs. For a custom library directory, set `LIBRARY_PATH` for
the build and `LD_LIBRARY_PATH` wherever the driver runs. The Ubuntu CI job
installs the libraries in `/usr/lib` and runs `ldconfig` to register them.
See the [Ubuntu CI setup](.github/workflows/ci.yml) and its
[Bitwuzla installer](scripts/install_ci_bitwuzla.py#L23-L52).

Register that toolchain, or set `xls_bundle = "@proof_xls_toolchain//:bundle"`
on the test to select the proof driver and Lean independently of DSLX lowering.
The driver must provide `ir-fn-lean-prepare` and `ir-fn-lean-check`.

Lean is optional for other rules. Its artifact source can be configured
independently of XLS. With `download_only`, Bazel verifies the official
release archive against a pinned SHA-256. Checksums are included for Lean
4.34.1 on Linux and macOS, on x86-64 and AArch64. To use an installation,
set `installed_lean_root_prefix` and `lean_version`. The default
`installed_only` source selects `<installed_lean_root_prefix>/<lean_version>`.
The `auto` source checks the same location first and falls back to the pinned
download. The distribution must include `bin/lean`, `bin/cadical`,
`lib/lean` and `src/lean`.

Run the [examples](testdata/ir_fn_lean_equiv/BUILD.bazel) from this
repository with:

```sh
bazel test //testdata/ir_fn_lean_equiv:dslx_identity_test //testdata/ir_fn_lean_equiv:identity_test
```

The test writes `ir_fn_lean_equiv.json` to Bazel's undeclared test outputs.
The report includes the audit result and, for drivers supporting it, the
`native_checks_replayed` count. To inspect the generated proposition and
Lean functions, build the test with `--output_groups=lean_target`.

### `netlist_lean_equiv_test` - check a supplied Lean proof of netlist equivalence

Mechanically converts two Liberty-backed mapped Verilog netlists into g8r
graphs and Lean circuits, then runs a supplied proof of their equivalence.
Use the same Lean toolchain setup as the DSLX and IR rules above. The
registered toolchain is the default. Set `xls_bundle` on the test to select
a different driver and Lean installation for both conversion and checking.
The driver must support `--proof-theorem` on `g8r-lean-check`. The development
toolchain in [MODULE.bazel](MODULE.bazel) pins a revision with this support.

```starlark
load("@rules_xlsynth//:rules.bzl", "netlist_lean_equiv_test")

netlist_lean_equiv_test(
    name = "adder_equiv_test",
    lhs = ":reference_netlist",
    lhs_sha256 = "<64-character SHA-256>",
    rhs = ":optimized_netlist",
    rhs_sha256 = "<64-character SHA-256>",
    liberty_proto = ":cells_liberty_proto",
    lhs_top = "adder",
    rhs_top = "adder",
    logic_cone_sources = ["input_port:a", "input_port:b"],
    logic_cone_sinks = ["output_port:sum"],
    proof = "proof/Adder.lean",
    proof_theorem = "Adder.equivalent",
)
```

`lhs` and `rhs` each provide exactly one netlist file. Workspace files,
generated outputs, and external-repository files are accepted. The single
`liberty_proto` is used for both sides. The hash attributes are SHA-256 over
the exact file contents, decompressed first for `.gz` inputs. Whitespace and
comments count. A build action verifies each hash before conversion and writes
the exact verified bytes consumed by `gv2g8r`. A mismatch reports the side,
expected and actual hashes, and which pin to update after regenerating the proof.

Optional extraction attributes are:

- `lhs_top`, `rhs_top`: module selection; omit when unambiguous.
- `logic_cone_sources`, `logic_cone_sinks`: shared lists of compact selectors
  applied to both netlists.
- `lhs_logic_cone_sources`, `lhs_logic_cone_sinks`, `rhs_logic_cone_sources`,
  `rhs_logic_cone_sinks`: per-side selector lists for different boundaries.
- `collapse_sequential_cells`: collapse reached pipeline registers; default `False`.
- `collapse_load_enable_feedback`: collapse recognized load-enable feedback
  with zero prior state; default `False` and requires `collapse_sequential_cells`.

Shared and per-side selector modes are mutually exclusive. Empty lists count as
omitted. With no selectors, both sides use their complete module interfaces; in
per-side mode, an omitted side uses its complete interface. A non-empty source
list requires a non-empty sink list for that selection. Selector order is
preserved when forwarding repeated `--cone_sources` and `--cone_sinks` flags to
`gv2g8r`.

Selectors use the driver's compact syntax, such as `input_port:data`,
`cell_output_regex:state_reg_[0-9]+:Q`, and `output_port:result`. Per-side
selectors can use aliases to produce matching interfaces from different names:

```starlark
load("@rules_xlsynth//:rules.bzl", "netlist_lean_equiv_test")

netlist_lean_equiv_test(
    name = "renamed_ports_equiv_test",
    lhs = ":reference_netlist",
    lhs_sha256 = "<64-character SHA-256>",
    rhs = ":optimized_netlist",
    rhs_sha256 = "<64-character SHA-256>",
    liberty_proto = ":cells_liberty_proto",
    proof = "proof/Adder.lean",
    proof_theorem = "Adder.equivalent",
    lhs_logic_cone_sources = ["data=input_port:reference_data"],
    lhs_logic_cone_sinks = ["result=output_port:reference_result"],
    rhs_logic_cone_sources = ["data=input_port:optimized_data"],
    rhs_logic_cone_sinks = ["result=output_port:optimized_result"],
)
```

The initial rule checks combinational `GateFn` equivalence. Reached residual
state is rejected. Extracted input and output ports must have matching names
and widths in the same order.

The build creates the two `.g8r` graphs and a Lean target directory containing
`Lhs.aag`, `Rhs.aag`, shared support modules, `Target.lean`, and `Check.lean`.
`Target.lean` embeds both AAG files through the shared loader and defines their
equivalence proposition. Inspect that directory while developing a proof with:

```shell
bazel build //path:adder_equiv_test --output_groups=lean_target
```

The `proof` file is a Lean module that defines `proof_theorem`. For example,
`proof/Adder.lean` can import `Target` and any local modules listed in
`proof_srcs`, then declare `theorem Adder.equivalent : Target.Equivalent`.
The verifier replays the compiled proof, checks that the selected theorem
comes from the entry module and has the generated circuit-equivalence type,
and audits its transitive dependencies. The default allows replay of closed
native Boolean checks. Set `allow_native_checks = False` to kernel-check
the AAG parsing witnesses and require a proof with zero native checks.

Under `bazel test`, `netlist_lean_equiv.json` records the verified netlist
hashes in `netlist_sha256` and the SHA-256 digests of the prepared
`Lhs.aag` and `Rhs.aag` files in `aag_sha256.lhs` and `aag_sha256.rhs`.
It also records cone selections, versions, timing, and Lean diagnostics. A
successful check records `audit_performed: true` and `native_checks_replayed`.

The checked-in examples exercise these cases:

- `basic` proves the equivalence in strict mode. [Kernel proof](testdata/netlist_lean_equiv/Proof/Kernel.lean)
- `equivalent` proves the reassociated three-input AND equivalent using a
  gzip-compressed RHS and per-side selectors. [Native proof](testdata/netlist_lean_equiv/Proof/Decision.lean)
- `pipeline_registers`: ordinary two-stage DFF pipeline collapsing with
  load-enable feedback collapsing disabled.
- `pipeline`: selected cone boundaries with pipeline and load-enable feedback
  collapsing enabled.
- `with_helpers`: `Proof/WithHelpers.lean` and two helper modules exercising
  dependency ordering and `bv_decide`.

These proof targets can be run directly with Bazel.

```shell
bazel test \
  //testdata/netlist_lean_equiv:basic \
  //testdata/netlist_lean_equiv:equivalent \
  //testdata/netlist_lean_equiv:pipeline_registers \
  //testdata/netlist_lean_equiv:pipeline \
  //testdata/netlist_lean_equiv:with_helpers
```

CI runs `basic`, `equivalent`, and `pipeline` and requires Lean to reject the
proof for an inequivalent RHS. These tests use the Git-pinned netlist proof
driver and Lean 4.34.1. Run them locally with
`python3 run_presubmit.py -k run_netlist_lean_equiv_tests`.

Expected rejections and toolchain configuration are separate Bazel `py_test`
targets:

- `netlist_lean_equiv_rejects_sha256_mismatch_and_inequivalent_netlists_test`
  checks that a wrong digest and an inequivalent RHS are rejected for the
  expected reasons.
- `netlist_lean_equiv_rejects_uncollapsed_registers_and_incomplete_cones_test`
  checks errors for reached uncollapsed registers, disabled load-enable
  feedback collapsing, an invalid combination of collapse settings, and an
  omitted source required by a sink.
- `netlist_lean_equiv_toolchain_configuration_test` uses `basic` to check
  installed Lean, downloads, `auto` fallback, and missing configuration errors.

These manual local tests invoke Bazel in temporary workspaces and inherit the
existing local tool-path variables. Run them with:

```shell
RULES_XLSYNTH_TEST_DRIVER=/path/to/xlsynth-driver \
RULES_XLSYNTH_TEST_XLS_ROOT=/path/to/xls-release \
RULES_XLSYNTH_TEST_LEAN_ROOT=/path/to/lean-4.34.1 \
bazel test --nocache_test_results \
  //:netlist_lean_equiv_rejects_sha256_mismatch_and_inequivalent_netlists_test \
  //:netlist_lean_equiv_rejects_uncollapsed_registers_and_incomplete_cones_test \
  //:netlist_lean_equiv_toolchain_configuration_test
```

Use `--nocache_test_results` when validating rebuilt binaries at the same local
paths.

`RULES_XLSYNTH_TEST_BAZEL` and `RULES_XLSYNTH_TEST_BAZEL_STARTUP_OPTIONS` may
select the nested Bazel executable and startup options. If the required tool
paths are absent, the tests retain their existing skipped result. The same
Python file can still run all cases directly with
`python3 netlist_lean_equiv_integration_test.py` and the same environment.

### `ir_to_gates` - convert IR to gate-level analysis

Given an IR target (typically from `dslx_to_ir`) as input via `ir_src`, this rule runs the `ir2gates` tool to produce a text file containing gate-level analysis (e.g., gate counts, depth).

```starlark
load("@rules_xlsynth//:rules.bzl", "ir_to_gates")

ir_to_gates(
    name = "my_ir_gates_analysis",
    ir_src = ":my_dslx_library_ir",  # Target providing IrInfo
)
```

When the gate graph is large the "FRAIGing" optimization process can be slow, so there is a boolean option on the rule that allows users to disable it.

```starlark
load("@rules_xlsynth//:rules.bzl", "ir_to_gates")

ir_to_gates(
    name = "my_ir_gates_analysis_nofraig",
    ir_src = ":my_dslx_library_ir",
    fraig = False,
)
```

### `dslx_stitch_pipeline` - stitch pipeline stage functions

```starlark
load("@rules_xlsynth//:rules.bzl", "dslx_stitch_pipeline")

dslx_stitch_pipeline(
    name = "my_pipeline",
    lib = ":my_dslx_library",
    top = "foo",
)
```

#### Attributes (non-exhaustive)

* `stages` - optional explicit list of stage function names to stitch when auto-discovery is not desired.
* `input_valid_signal` / `output_valid_signal` - when provided, additional `valid` handshaking logic is generated.
* `reset` - name of the reset signal to thread through the generated wrapper. Use together with `reset_active_low` to control polarity.
* `reset_active_low` - `True` when the reset signal is active low (defaults to `False`).
* `flop_inputs` - `True` to insert an input register stage in front of the first stitched stage (defaults to `True`).
* `flop_outputs` - `True` to insert an output register stage after the final stage (defaults to `True`).

The `flop_inputs` and `flop_outputs` flags give fine-grained control over where pipeline registers are placed. For example, the `sample/BUILD.bazel` file contains demonstrations that verify:

* `flop_inputs = True,  flop_outputs = False` - only input side flops.
* `flop_inputs = False, flop_outputs = True` - only output side flops.

Corresponding golden SystemVerilog files live next to the BUILD file so you can observe the emitted RTL.
