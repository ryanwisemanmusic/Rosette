#!/bin/sh
# Run a command with the opt-in loader bridge. Does not modify the caller's environment.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../../.." && pwd)
manifest="$root/zig-out/lib/rosette_icd.json"
backend=${ROSETTE_VULKAN_ICD_BACKEND:-}
if [ "$#" -eq 0 ] || [ -z "$backend" ]; then
    echo "Usage: ROSETTE_VULKAN_ICD_BACKEND=/absolute/path/libMoltenVK.dylib $0 command [args...]" >&2
    exit 2
fi
case "$backend" in
    /*.dylib) ;;
    *) echo "Backend must be an absolute .dylib path" >&2; exit 2 ;;
esac
if [ ! -f "$backend" ] || [ ! -f "$manifest" ] || [ ! -f "$root/zig-out/lib/libvulkan_rosette.dylib" ]; then
    echo "Missing backend or bridge. Build with zig build vulkan-icd -Doptimize=ReleaseFast" >&2
    exit 2
fi
export ROSETTE_VULKAN_ICD_BACKEND="$backend"
export VK_DRIVER_FILES="$manifest"
exec "$@"
