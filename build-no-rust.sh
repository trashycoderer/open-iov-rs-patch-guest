#!/usr/bin/env bash
# Build kmod/vgpu_rs.ko from the precompiled Rust library: no Rust toolchain needed.
# Needs make, gcc, binutils and the headers of the target kernel (x86_64 only).
#   ./build-no-rust.sh            # running kernel
#   KDIR=/path ./build-no-rust.sh # another kernel's headers
set -euo pipefail
cd "$(dirname "$0")/kmod"
KDIR="${KDIR:-/lib/modules/$(uname -r)/build}"
LIB=../prebuilt/libvgpu_staticlib.a
die() { echo "ERROR: $*" >&2; exit 1; }

[ "$(uname -m)" = x86_64 ] || die "the prebuilt library is x86_64 only"
for t in make gcc ld objcopy nm; do
	command -v "$t" >/dev/null || die "'$t' is missing: apt install build-essential"
done
[ -e "$KDIR/Makefile" ] || die "no kernel headers in $KDIR: apt install proxmox-headers-$(uname -r)"
(cd ../prebuilt && sha256sum -c --quiet SHA256SUMS) || die "prebuilt library is damaged"
# The library must come from the Rust sources in this checkout, or fixes would be missing.
sources="$(cd .. && find core hw ffi staticlib Cargo.toml Cargo.lock -type f \
	\( -path '*/src/*.rs' -o -name Cargo.toml -o -name Cargo.lock \) -print0 |
	LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)"
[ "$sources" = "$(cat ../prebuilt/SOURCES.sha256)" ] ||
	die "the prebuilt library does not match the Rust sources: update your checkout, or build with scripts/vgpu-rs-ctl.sh build"

# Same link step as the rust-obj target in kmod/Makefile.
syms="$(awk '/^SYMS[[:space:]]*:=/,/^$/' Makefile | sed 's/^SYMS[[:space:]]*:=//; s/\\//g')"
undef=() keep=()
for s in $syms; do undef+=(-u "$s"); keep+=("--keep-global-symbol=$s"); done
ld -r --gc-sections "${undef[@]}" --whole-archive "$LIB" -o vgpu_rs_rust.o_shipped
objcopy --remove-section=.llvmbc --remove-section=.llvmcmd "${keep[@]}" vgpu_rs_rust.o_shipped
defined="$(nm --defined-only -g vgpu_rs_rust.o_shipped | awk '{print $3}')"
for s in $syms; do
	grep -qx "$s" <<<"$defined" || die "symbol $s is missing from the Rust object"
done

rm -f ./*.o vgpu_rs.ko
make -C "$KDIR" M="$PWD" modules
[ -f vgpu_rs.ko ] || die "vgpu_rs.ko was not produced"
echo
echo "Built $PWD/vgpu_rs.ko for kernel $(modinfo -F vermagic vgpu_rs.ko 2>/dev/null || echo "$KDIR")"
