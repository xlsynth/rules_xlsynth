# SPDX-License-Identifier: Apache-2.0

"""Provider for a package containing blocks."""

BlockIrInfo = provider(
    doc = "Contains a package-form block IR artifact and its selected top.",
    fields = {
        "ir_file": "The block IR file, which may contain PIR extensions.",
        "top": "The selected block name.",
    },
)
