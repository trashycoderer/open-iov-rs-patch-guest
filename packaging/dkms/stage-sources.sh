#!/usr/bin/env bash
# Single-source-of-truth DKMS source tree stager for vgpu_rs tarballs, .deb, and .rpm.
# Usage: stage-sources.sh <repo_root> <version> <rust_obj_path> <dest_dir>
set -euo pipefail

if [[ $# -ne 4 ]]; then
  echo "Usage: $0 <repo_root> <version> <rust_obj_path> <dest_dir>" >&2
  exit 2
fi

REPO_ROOT="$1"
VER="$2"
RUST_OBJ="$3"
DEST_DIR="$4"

if [[ ! "${VER}" =~ ^[0-9A-Za-z.+~_-]+$ ]]; then
  echo "ERROR: invalid version '${VER}'" >&2
  exit 2
fi
if [[ ! -f "${RUST_OBJ}" ]]; then
  echo "ERROR: prebuilt Rust kernel object not found at '${RUST_OBJ}'" >&2
  exit 1
fi

rm -rf "${DEST_DIR}"
mkdir -p "${DEST_DIR}/include" "${DEST_DIR}/scripts"

sed -E "s/^PACKAGE_VERSION=.*/PACKAGE_VERSION=\"${VER}\"/" \
  "${REPO_ROOT}/kmod/dkms.conf" > "${DEST_DIR}/dkms.conf"

cp "${REPO_ROOT}/kmod/Kbuild" "${DEST_DIR}/"
cp \
  "${REPO_ROOT}/kmod/vgpu_rs_kmod.c" \
  "${REPO_ROOT}/kmod/vgpu_rs_ce_scrub.c" \
  "${REPO_ROOT}/kmod/mdev_compat.c" \
  "${REPO_ROOT}/kmod/mdev_compat.h" \
  "${REPO_ROOT}/kmod/mdev_vfio.c" \
  "${REPO_ROOT}/kmod/mdev_mmu.c" \
  "${REPO_ROOT}/kmod/mdev_ce.c" \
  "${REPO_ROOT}/kmod/mdev_rpc.c" \
  "${REPO_ROOT}/kmod/mdev_bar.c" \
  "${REPO_ROOT}/kmod/mdev_trace.c" \
  "${REPO_ROOT}/kmod/vgpu_rs_ce_shadow.c" \
  "${REPO_ROOT}/kmod/vgpu_rs_kmod.h" \
  "${REPO_ROOT}/kmod/vgpu_rs_mdev_internal.h" \
  "${REPO_ROOT}/kmod/vgpu_rs_ce_shadow.h" \
  "${REPO_ROOT}/kmod/vgpu_rs_fault_test.h" \
  "${REPO_ROOT}/kmod/vgpu_rs_host_video.h" \
  "${DEST_DIR}/"

cp "${RUST_OBJ}" "${DEST_DIR}/vgpu_rs_rust.o_shipped"
cp "${REPO_ROOT}/include/vgpu_rs.h" "${DEST_DIR}/vgpu_rs.h"
cp "${REPO_ROOT}/include/vgpu_rs.h" "${DEST_DIR}/include/vgpu_rs.h"
cp "${REPO_ROOT}/scripts/vgpu-rs-ctl.sh" "${DEST_DIR}/scripts/vgpu-rs-ctl.sh"
cp "${REPO_ROOT}/scripts/probe-gpu.sh" "${DEST_DIR}/scripts/probe-gpu.sh"
cp "${REPO_ROOT}/scripts/vgpu-diagnose.sh" "${DEST_DIR}/scripts/vgpu-diagnose.sh"
cp "${REPO_ROOT}/scripts/extract_gb20b_bundle.py" "${DEST_DIR}/scripts/extract_gb20b_bundle.py"
chmod 0755 \
  "${DEST_DIR}/scripts/vgpu-rs-ctl.sh" \
  "${DEST_DIR}/scripts/probe-gpu.sh" \
  "${DEST_DIR}/scripts/vgpu-diagnose.sh" \
  "${DEST_DIR}/scripts/extract_gb20b_bundle.py"
cp "${REPO_ROOT}/LICENSE" "${REPO_ROOT}/README.md" "${DEST_DIR}/"

# Hard fail if any non-production fault-injection or opt-in host-video C source is present.
test ! -e "${DEST_DIR}/vgpu_rs_fault_hooks.c"
test ! -e "${DEST_DIR}/vgpu_rs_hv_optin.c"

# Verify EVERY object listed in Kbuild's production vgpu_rs-y has its matching .c or .o_shipped.
for obj in $(awk -F':=' '/^vgpu_rs-y/{print $2}' "${REPO_ROOT}/kmod/Kbuild"); do
  base="${obj%.o}"
  if [[ ! -f "${DEST_DIR}/${base}.c" && ! -f "${DEST_DIR}/${base}.o_shipped" ]]; then
    echo "ERROR: Kbuild production object ${obj} missing source/prebuilt in staged DKMS tree!" >&2
    exit 1
  fi
done
