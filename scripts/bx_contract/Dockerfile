# SPDX-License-Identifier: Apache-2.0
ARG DRIVER_IMAGE=scratch
FROM ${DRIVER_IMAGE} AS tools

# The pinned driver image supplies Rust, Cargo sources, protoc, libxls,
# the DSLX standard library and Lean. Complete the Bazel runtime bundle.
COPY scripts/bx_contract/downloads.sha256 /downloads.sha256
RUN --mount=type=secret,id=ca_bundle,target=/etc/ssl/certs/ca-certificates.crt \
    set -eu; cd /opt/xls; \
    curl -fsSL --retry 3 https://releases.bazel.build/9.1.0/release/bazel-9.1.0-linux-x86_64 -o bazel; \
    curl -fsSL --retry 3 https://codeload.github.com/bazelbuild/bazel-central-registry/tar.gz/7f77872a5eb3e30129374eb4892a9a1f452529f2 -o registry.tar.gz; \
    for tool in $(awk '/-ubuntu2004$/ {print $2}' /downloads.sha256); do \
        curl -fsSL --retry 3 "https://github.com/xlsynth/xlsynth/releases/download/v0.65.2/$tool" -o "$tool"; \
    done; \
    sha256sum -c /downloads.sha256; \
    for file in *-ubuntu2004; do install "$file" "${file%-ubuntu2004}"; rm "$file"; done; \
    install bazel /usr/local/bin/bazel; rm bazel; \
    mkdir /opt/registry /opt/lean-versions; \
    tar -xzf registry.tar.gz --strip-components=1 -C /opt/registry; rm registry.tar.gz; \
    ln -s /opt/lean /opt/lean-versions/4.34.1

# Share the large Lean installation with the driver build. Remove the
# source and build tree before running Bazel against the installed binary.
FROM tools AS driver
WORKDIR /
RUN --network=none cd /src && cargo build --frozen -p xlsynth-driver && \
    install target/debug/xlsynth-driver /opt/xlsynth-driver && cd / && rm -rf /src

COPY *.bzl *.py MODULE.bazel BUILD.bazel /rules/
COPY config /rules/config
COPY testdata/bx_contract /fixture
COPY scripts/bx_contract/MODULE.bazel scripts/bx_contract/check.py /fixture/
WORKDIR /fixture

# Fetch only. Keep verified downloads and discard the entire output base.
RUN --mount=type=secret,id=java_cacerts \
    set -eu; \
    mkdir /fetch; \
    set --; \
    if [ -f /run/secrets/java_cacerts ]; then set -- --host_jvm_args=-Djavax.net.ssl.trustStore=/run/secrets/java_cacerts; fi; \
    bazel --batch --ignore_all_rc_files --output_user_root=/fetch "$@" fetch \
        --registry=file:///opt/registry --repository_cache=/opt/downloads \
        //:interface //:rtl //:checked_package_test; \
    rm -rf /fetch

CMD ["env", "-i", "HOME=/root", "PATH=/usr/local/bin:/usr/bin:/bin", "python3", "check.py", "-v"]
