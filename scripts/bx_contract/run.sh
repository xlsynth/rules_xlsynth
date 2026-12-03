#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Run the same clean Linux x86-64 proof check locally and in CI.
set -euo pipefail
cd "$(dirname "$0")/../.."

revision=7c8273694fae15ff33af52a98265969a3596937c
# Hash the Git archive independently of the server's gzip settings.
archive_sha256=4216def3bd809eb51e8e90baed42a7dac48510be4dfcf8223a6f7fef67446926
work=$(mktemp -d)
deps=rules-xlsynth-bx-deps:${work##*/}
test_image=rules-xlsynth-bx-test:${work##*/}
cleanup() {
    docker image rm "$test_image" "$deps" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

curl -fsSL --retry 3 "https://codeload.github.com/xlsynth/xlsynth-crate/tar.gz/$revision" -o "$work/source.tar.gz"
gzip -d "$work/source.tar.gz"
echo "$archive_sha256  $work/source.tar" | sha256sum -c -
mkdir "$work/source"
tar -xf "$work/source.tar" --strip-components=1 -C "$work/source"

# Fetches may need the system trust store behind a TLS proxy. The downloads
# remain pinned. Neither the trust store nor host files are mounted at test time.
trust=()
if [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
    trust+=(--secret id=ca_bundle,src=/etc/ssl/certs/ca-certificates.crt)
fi
docker build "${trust[@]}" --target proof-deps -t "$deps" \
    -f "$work/source/scripts/bx_contract/Dockerfile" "$work/source"
if [[ -f /etc/ssl/certs/java/cacerts ]]; then
    trust+=(--secret id=java_cacerts,src=/etc/ssl/certs/java/cacerts)
fi
docker build "${trust[@]}" --build-arg DRIVER_IMAGE="$deps" --no-cache-filter driver -t "$test_image" \
    -f scripts/bx_contract/Dockerfile .
docker run --rm --network=none "$test_image"
