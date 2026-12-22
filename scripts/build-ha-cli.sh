#!/bin/sh
set -eu

HA_CLI_VERSION="6.2.0"
HA_CLI_SHA256="d49491e11b7ac5100c6a63fa364bc20b2f1a8545751ef4a531deddbae41b581d"

cd "$(dirname "$0")/.."

cache_dir=".build/ha-cli"
tarball="${cache_dir}/cli-${HA_CLI_VERSION}.tar.gz"
src_dir="${cache_dir}/src-${HA_CLI_VERSION}"
binary_path="${cache_dir}/ha-cli-${HA_CLI_VERSION}"
license_path="${cache_dir}/LICENSE-${HA_CLI_VERSION}"

mkdir -p "$cache_dir"

if [ -x "$binary_path" ] && [ -f "$license_path" ]; then
    exit 0
fi

if ! command -v go >/dev/null 2>&1; then
    echo "Error: Go toolchain is required to build home-assistant/cli (${HA_CLI_VERSION})." >&2
    exit 1
fi

if [ ! -f "$tarball" ]; then
    tmp_tarball="${tarball}.tmp.$$"
    trap 'rm -f "$tmp_tarball"' EXIT
    curl -fsSL "https://github.com/home-assistant/cli/archive/refs/tags/${HA_CLI_VERSION}.tar.gz" -o "$tmp_tarball"
    mv "$tmp_tarball" "$tarball"
    trap - EXIT
fi

actual_sha256=$(shasum -a 256 "$tarball" | awk '{print $1}')
if [ "$actual_sha256" != "$HA_CLI_SHA256" ]; then
    rm -f "$tarball"
    echo "Error: SHA-256 mismatch for home-assistant/cli ${HA_CLI_VERSION}." >&2
    echo "Expected: ${HA_CLI_SHA256}" >&2
    echo "Actual:   ${actual_sha256}" >&2
    exit 1
fi

rm -rf "$src_dir"
mkdir -p "$src_dir"
tar -xzf "$tarball" --strip-components=1 -C "$src_dir"

tmp_binary="${binary_path}.tmp.$$"
trap 'rm -f "$tmp_binary"' EXIT
(
    cd "$src_dir"
    CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build \
        -trimpath \
        -ldflags="-s -w -X github.com/home-assistant/cli/client.Version=${HA_CLI_VERSION}" \
        -o "../$(basename "$tmp_binary")" \
        .
)
mv "$tmp_binary" "$binary_path"
trap - EXIT
cp "${src_dir}/LICENSE" "$license_path"
