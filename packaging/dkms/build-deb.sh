#!/usr/bin/env bash
# Build an architecture-specific Debian/Ubuntu/Proxmox DKMS .deb package for vgpu_rs.
# Usage: build-deb.sh --version <VER> --arch <x86_64|aarch64> --rust-obj <PATH> --out <DIR>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

VER=""
ARCH=""
RUST_OBJ=""
OUT_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)  VER="${2:-}"; shift 2 ;;
    --arch)     ARCH="${2:-}"; shift 2 ;;
    --rust-obj) RUST_OBJ="${2:-}"; shift 2 ;;
    --out)      OUT_DIR="${2:-}"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 --version <VER> --arch <x86_64|aarch64> --rust-obj <PATH> --out <DIR>"
      exit 0
      ;;
    *)
      echo "ERROR: unknown option '$1'" >&2
      exit 2
      ;;
  esac
done

[[ -n "${VER}" && -n "${ARCH}" && -n "${RUST_OBJ}" && -n "${OUT_DIR}" ]] || {
  echo "ERROR: --version, --arch, --rust-obj, and --out are required" >&2
  exit 2
}

if [[ ! "${VER}" =~ ^[0-9][0-9A-Za-z.+~-]*$ ]]; then
  echo "ERROR: invalid version '${VER}'" >&2
  exit 2
fi

case "${ARCH}" in
  x86_64|amd64)  DEB_ARCH="amd64" ;;
  aarch64|arm64) DEB_ARCH="arm64" ;;
  *)
    echo "ERROR: unsupported arch '${ARCH}' (expected x86_64 or aarch64)" >&2
    exit 2
    ;;
esac

# Convert upstream semver pre-release dash (e.g. 0.8.0-alpha.2) to Debian tilde
# (0.8.0~alpha.2) so pre-releases sort strictly before final 0.8.0 in dpkg.
DEB_VER="${VER//-/\~}"
DKMS_VER="${VER}"

command -v dpkg-deb >/dev/null 2>&1 || {
  echo "ERROR: dpkg-deb not found in PATH" >&2
  exit 1
}

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

ROOT="${WORK}/pkg"
mkdir -p \
  "${ROOT}/DEBIAN" \
  "${ROOT}/usr/src" \
  "${ROOT}/usr/lib/modprobe.d" \
  "${ROOT}/usr/sbin"

bash "${SCRIPT_DIR}/stage-sources.sh" \
  "${REPO_ROOT}" "${DKMS_VER}" "${RUST_OBJ}" "${ROOT}/usr/src/vgpu_rs-${DKMS_VER}"

install -m 0644 "${SCRIPT_DIR}/vgpu_rs-dkms.conf" \
  "${ROOT}/usr/lib/modprobe.d/vgpu_rs-dkms.conf"
ln -s "/usr/src/vgpu_rs-${DKMS_VER}/scripts/vgpu-rs-ctl.sh" \
  "${ROOT}/usr/sbin/vgpu-rs-ctl"

INSTALLED_KB="$(du -sk "${ROOT}/usr" | awk '{print $1}')"

cat > "${ROOT}/DEBIAN/control" <<EOF
Package: vgpu-rs-dkms
Version: ${DEB_VER}
Section: kernel
Priority: optional
Architecture: ${DEB_ARCH}
Maintainer: open-iov-rs Maintainers <noreply@github.com>
Depends: dkms (>= 2.8), build-essential
Recommends: uuid-runtime
Installed-Size: ${INSTALLED_KB}
Homepage: https://github.com/luke/open-iov-rs
Description: Experimental Verus-verified NVIDIA VFIO-mdev vGPU DKMS driver
 Out-of-tree Linux VFIO-mdev kernel module (vgpu_rs.ko) with a prebuilt
 Verus/Kani-verified panic-never Rust isolation core for NVIDIA Turing,
 Ampere, Ada Lovelace, Blackwell, and DGX Spark GB10 GPUs.
 .
 Installs a modprobe blacklist at /usr/lib/modprobe.d/vgpu_rs-dkms.conf
 so the module is only loaded explicitly with bdf=<BDF> hazard_ack=1 boot_gsp=1.
EOF

cat > "${ROOT}/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
PKG="vgpu_rs"
VER="${DKMS_VER}"
if [ "\$1" = "configure" ] || [ "\$1" = "abort-upgrade" ]; then
  if command -v dkms >/dev/null 2>&1; then
    if ! dkms status -m "\${PKG}" -v "\${VER}" 2>/dev/null | grep -Fq "\${VER}"; then
      dkms add -m "\${PKG}" -v "\${VER}"
    fi
    if [ -d "/lib/modules/\$(uname -r)/build" ]; then
      dkms build -m "\${PKG}" -v "\${VER}" -k "\$(uname -r)"
      dkms install -m "\${PKG}" -v "\${VER}" -k "\$(uname -r)" --force
    fi
  fi
fi
exit 0
EOF

cat > "${ROOT}/DEBIAN/prerm" <<EOF
#!/bin/sh
set -e
PKG="vgpu_rs"
VER="${DKMS_VER}"
if [ "\$1" = "remove" ] || [ "\$1" = "upgrade" ] || [ "\$1" = "deconfigure" ]; then
  if command -v dkms >/dev/null 2>&1; then
    dkms remove -m "\${PKG}" -v "\${VER}" --all 2>/dev/null || true
  fi
fi
exit 0
EOF

chmod 0755 "${ROOT}/DEBIAN/postinst" "${ROOT}/DEBIAN/prerm"

mkdir -p "${OUT_DIR}"
# Keep tilde (${DEB_VER}) inside DEBIAN/control for dpkg version ordering,
# while using ${VER} (no '~') in the filename because GitHub Releases rewrites
# '~' to '.' in uploaded asset names and would break SHA256SUMS verification.
OUT_DEB="${OUT_DIR}/vgpu-rs-dkms_${VER}_${DEB_ARCH}.deb"
dpkg-deb --root-owner-group --build "${ROOT}" "${OUT_DEB}"
echo "Built ${OUT_DEB}"
