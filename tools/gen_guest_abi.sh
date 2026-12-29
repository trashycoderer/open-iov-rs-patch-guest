#!/usr/bin/env bash
# Regenerate hw/src/guest_abi_tables.rs and docs/GUEST_ABI_REPORT.md.
#
#   tools/gen_guest_abi.sh [work-dir]
#
# Needs git, python3 and the `libclang` Python package. Downloads the 570-590
# tags of NVIDIA's open-gpu-kernel-modules into the work directory (several GB
# of checkouts); nothing from NVIDIA is copied into this repository.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
work="${1:-$(mktemp -d)}"
py="${PYTHON:-python3}"
url=https://github.com/NVIDIA/open-gpu-kernel-modules

mkdir -p "$work/src" "$work/abi"
[ -d "$work/ogkm" ] || git clone --quiet --bare --filter=blob:none "$url" "$work/ogkm"

tags="$(git -C "$work/ogkm" tag -l '570.*' '575.*' '580.*' '590.*')"
for tag in $tags; do
	[ -s "$work/abi/$tag.json" ] && continue
	tree="$work/src/$tag"
	mkdir -p "$tree"
	git -C "$work/ogkm" archive "$tag" src/common src/nvidia | tar -x -C "$tree"
	"$py" "$repo/tools/abi_extract.py" "$tree" "$tag" "$work/abi/$tag.json"
	rm -rf "$tree"
done

"$py" "$repo/tools/abi_emit.py" "$work/abi" \
	"$repo/hw/src/guest_abi_tables.rs" "$repo/docs/GUEST_ABI_REPORT.md"
