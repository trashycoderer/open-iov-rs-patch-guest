#!/usr/bin/env bash
# Self-test for packaging/dkms/ (syntax, Kbuild completeness, modprobe blacklist,
# and real .deb / .rpm package build verification when dpkg-deb / rpmbuild exist).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

bash -n "${REPO_ROOT}"/packaging/dkms/*.sh

grep -qx 'blacklist vgpu_rs' "${REPO_ROOT}/packaging/dkms/vgpu_rs-dkms.conf"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# Create a synthetic dummy vgpu_rs_rust.o_shipped solely for packaging layout testing.
DUMMY_OBJ="${TMP}/vgpu_rs_rust.o_shipped"
printf 'FAKE_RUST_OBJ' > "${DUMMY_OBJ}"

# 1. Verify stage-sources.sh stages every production Kbuild object and excludes fault/hv C files.
STAGED="${TMP}/staged"
bash "${REPO_ROOT}/packaging/dkms/stage-sources.sh" "${REPO_ROOT}" "0.8.0-alpha.2" "${DUMMY_OBJ}" "${STAGED}"
test -f "${STAGED}/dkms.conf"
test -f "${STAGED}/Kbuild"
test -f "${STAGED}/vgpu_rs_rust.o_shipped"
test -f "${STAGED}/vgpu_rs_host_video.h"
test -f "${STAGED}/scripts/vgpu-rs-ctl.sh"
test -f "${STAGED}/scripts/probe-gpu.sh"
test -f "${STAGED}/scripts/extract_gb20b_bundle.py"
test ! -e "${STAGED}/vgpu_rs_fault_hooks.c"
test ! -e "${STAGED}/vgpu_rs_hv_optin.c"
grep -qx 'PACKAGE_VERSION="0.8.0-alpha.2"' "${STAGED}/dkms.conf"

# 2. If dpkg-deb is installed (e.g. Ubuntu CI / Debian / Proxmox), build & inspect a real .deb!
if command -v dpkg-deb >/dev/null 2>&1; then
  bash "${REPO_ROOT}/packaging/dkms/build-deb.sh" \
    --version "0.8.0-alpha.2" \
    --arch "x86_64" \
    --rust-obj "${DUMMY_OBJ}" \
    --out "${TMP}/out-deb"
  DEB="${TMP}/out-deb/vgpu-rs-dkms_0.8.0-alpha.2_amd64.deb"
  test -f "${DEB}"
  dpkg-deb --info "${DEB}" > "${TMP}/deb.info"
  dpkg-deb --contents "${DEB}" > "${TMP}/deb.contents"
  grep -q 'Architecture: amd64' "${TMP}/deb.info"
  grep -q 'Version: 0.8.0~alpha.2' "${TMP}/deb.info"
  grep -q './usr/lib/modprobe.d/vgpu_rs-dkms.conf' "${TMP}/deb.contents"
  grep -q './usr/src/vgpu_rs-0.8.0-alpha.2/dkms.conf' "${TMP}/deb.contents"
  grep -q './usr/sbin/vgpu-rs-ctl' "${TMP}/deb.contents"
  if grep -Eq 'vgpu_rs_fault_hooks\.c|vgpu_rs_hv_optin\.c' "${TMP}/deb.contents"; then
    echo "ERROR: non-production C source leaked into .deb!" >&2
    exit 1
  fi
  echo "PASS: .deb DKMS package build & contents verified (${DEB})"
else
  echo "SKIP: dpkg-deb not installed on this host"
fi

# 3. If rpmbuild is installed, build & inspect a real .rpm!
if command -v rpmbuild >/dev/null 2>&1; then
  bash "${REPO_ROOT}/packaging/dkms/build-rpm.sh" \
    --version "0.8.0-alpha.2" \
    --arch "x86_64" \
    --rust-obj "${DUMMY_OBJ}" \
    --out "${TMP}/out-rpm"
  RPM="${TMP}/out-rpm/vgpu-rs-dkms-0.8.0-0.1.alpha.2.x86_64.rpm"
  test -f "${RPM}"
  rpm -qlp "${RPM}" > "${TMP}/rpm.contents"
  grep -qx '/usr/lib/modprobe.d/vgpu_rs-dkms.conf' "${TMP}/rpm.contents"
  grep -qx '/usr/src/vgpu_rs-0.8.0-alpha.2/dkms.conf' "${TMP}/rpm.contents"
  grep -qx '/usr/sbin/vgpu-rs-ctl' "${TMP}/rpm.contents"
  if grep -Eq 'vgpu_rs_fault_hooks\.c|vgpu_rs_hv_optin\.c' "${TMP}/rpm.contents"; then
    echo "ERROR: non-production C source leaked into .rpm!" >&2
    exit 1
  fi
  echo "PASS: .rpm DKMS package build & contents verified (${RPM})"
else
  echo "SKIP: rpmbuild not installed on this host"
fi

echo "PASS: DKMS packaging self-tests passed!"
