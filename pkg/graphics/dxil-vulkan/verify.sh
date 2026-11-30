#!/usr/bin/env bash
set -euo pipefail

package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/rosette-dxil-vulkan.XXXXXX")"
printf 'DXIL/Vulkan probe build directory: %s\n' "$build_dir"

(cd "$package_dir/fixtures" && shasum -a 256 -c SHA256SUMS)

cmake -S "$package_dir" -B "$build_dir" \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_TESTING=ON
cmake --build "$build_dir" --parallel "${JOBS:-6}"
ctest --test-dir "$build_dir" --output-on-failure
